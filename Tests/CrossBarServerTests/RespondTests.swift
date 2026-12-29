import CrossBarMessages
import Foundation
import XCTest
@testable import CrossBarServer

/// The checks that every request passes, and pairing.
final class RespondTests: XCTestCase {
    func testOnlyKnownHostsAreAnswered() throws {
        let server = try TestServer()
        for path in ["/", "/nothing", "/api/v1/limits"] {
            for host in ["evil.example", "127.0.0.1", "127.0.0.1:1", "test-mac.example.ts.net", "[::1]:49210", ""] {
                XCTAssertEqual(server.send("GET", path, [("host", host)]).refusal, "403 forbidden_host", "\(host)\(path)")
            }
            XCTAssertEqual(server.send("GET", path, []).refusal, "403 forbidden_host")
            let two = [("host", TestServer.local), ("host", "evil.example")]
            XCTAssertEqual(server.send("GET", path, two).refusal, "403 forbidden_host")
        }
        let proxied = server.send("GET", "http://evil.example/", [("host", TestServer.local)])
        XCTAssertEqual(proxied.refusal, "403 forbidden_host")
        for host in [TestServer.local, "localhost:49210", "LOCALHOST:49210", TestServer.remote, "Test-Mac.Example.ts.net:8443"] {
            XCTAssertEqual(server.send("GET", "/", [("host", host)]).status, 200, host)
        }
        server.tell(#"{"type":"publish","origin":null}"#)
        XCTAssertEqual(server.send("GET", "/", [("host", TestServer.remote)]).status, 403)
    }

    func testThePortOfHttpsCanBeLeftOut() throws {
        for origin in ["https://a.ts.net", "https://a.ts.net:443"] {
            let server = try TestServer()
            server.tell(#"{"type":"publish","origin":"\#(origin)"}"#)
            for host in ["a.ts.net", "a.ts.net:443"] {
                XCTAssertEqual(server.send("GET", "/", [("host", host)]).status, 200)
                for from in ["https://a.ts.net", "https://a.ts.net:443"] {
                    let got = server.send("POST", "/api/v1/pair", [("host", host), ("origin", from)], "{}")
                    XCTAssertEqual(got.refusal, "400 bad_request")
                }
            }
            XCTAssertEqual(server.send("GET", "/", [("host", "a.ts.net:8443")]).status, 403)
        }
        for origin in ["http://a.ts.net", "https://", "https://a.ts.net/x", "a.ts.net"] {
            XCTAssertNil(ServerState.publishedHost(origin), origin)
        }
    }

    func testPathsAndMethods() throws {
        let server = try TestServer()
        func refusal(_ method: String, _ path: String) -> String { server.send(method, path, [("host", TestServer.local)]).refusal }
        for path in [
            "/index.html", "/app.js/", "/api", "/api/v1/", "/api/v2/limits", "/api/v1/changes/", "/api/v1/changes/a/b", "//"
        ] {
            XCTAssertEqual(refusal("GET", path), "404 unknown_path", path)
        }
        for (method, path) in [
            ("POST", "/"), ("OPTIONS", "/"), ("OPTIONS", "/api/v1/limits"), ("GET", "/api/v1/pair"),
            ("HEAD", "/api/v1/limits/refresh"), ("POST", "/api/v1/changes/a"), ("DELETE", "/api/v1/apps"), ("get", "/")
        ] {
            XCTAssertEqual(refusal(method, path), "405 method_not_allowed", "\(method) \(path)")
        }
        XCTAssertEqual(refusal("OPTIONS", "*"), "404 unknown_path")
        XCTAssertEqual(server.send("GET", "/app.js#a?b", [("host", TestServer.local)]).status, 200)
    }

    func testOnlyThePageItselfCanWrite() throws {
        let server = try TestServer()
        func pair(_ headers: [(String, String)]) -> String { server.send("POST", "/api/v1/pair", headers, #"{"code":"x"}"#).refusal }
        let forbidden = "403 forbidden_origin"
        for origin in [
            "https://evil.example", "null", "", "http://127.0.0.1:1", "https://127.0.0.1:49210", "http://localhost:49210",
            "http://127.0.0.1:49210/", "https://test-mac.example.ts.net:8443"
        ] {
            XCTAssertEqual(pair([("host", TestServer.local), ("origin", origin)]), forbidden, origin)
        }
        for origin in [
            "https://test-mac.example.ts.net", "https://test-mac.example.ts.net:10443", "http://test-mac.example.ts.net:8443",
            "http://127.0.0.1:49210"
        ] {
            XCTAssertEqual(pair([("host", TestServer.remote), ("origin", origin)]), forbidden, origin)
        }
        XCTAssertEqual(pair([("host", TestServer.local)]), forbidden)
        let two = [("host", TestServer.local), ("origin", "http://127.0.0.1:49210"), ("origin", "https://evil.example")]
        XCTAssertEqual(pair(two), forbidden)
        for (host, origin) in [
            (TestServer.local, "http://127.0.0.1:49210"), ("localhost:49210", "http://localhost:49210"),
            (TestServer.remote, "https://test-mac.example.ts.net:8443")
        ] {
            XCTAssertEqual(pair([("host", host), ("origin", origin)]), "410 no_code")
        }
    }

    func testOtherSitesCannotReadTheApi() throws {
        let server = try TestServer()
        let cookie = server.pair(canChange: true)
        for (site, status) in [("same-origin", 200), ("same-site", 403), ("cross-site", 403), ("none", 403)] {
            let headers = [("host", TestServer.local), ("cookie", cookie), ("sec-fetch-site", site)]
            XCTAssertEqual(server.send("GET", "/api/v1/apps", headers).status, status, site)
            XCTAssertEqual(server.send("GET", "/", headers).status, 200, "a link to the page works")
        }
    }

    func testTheApiNeedsAPairedPhone() throws {
        let server = try TestServer()
        let cookie = server.pair(canChange: true)
        let paths = [
            "/api/v1/limits", "/api/v1/limits/history", "/api/v1/limits/burn-rate", "/api/v1/usage", "/api/v1/apps",
            "/api/v1/changes/x"
        ]
        let token = String(cookie.dropFirst("crossbar=".count))
        XCTAssertTrue(cookie.hasPrefix("crossbar="))
        XCTAssertEqual(token.utf8.count, 64)
        for path in paths {
            for cookie in [
                "", "crossbar=", "crossbar=0000", "__Host-crossbar=\(token)", "xcrossbar=\(token)", "crossbar=\(token.uppercased())"
            ] {
                XCTAssertEqual(server.get(path, cookie).refusal, "401 not_paired", "\(path) \(cookie)")
            }
        }
        XCTAssertEqual(server.write("POST", "/api/v1/limits/refresh", "", "").status, 401)
        XCTAssertEqual(server.write("PUT", "/api/v1/changes/x", "", "").status, 401)
        XCTAssertEqual(server.get("/api/v1/apps", "a=b; \(cookie); c").status, 200)
        // The cookie of a loopback address is not one that the browser would only send over HTTPS.
        for (name, status) in [("crossbar", 401), ("__Host-crossbar", 200)] {
            let headers = [("host", TestServer.remote), ("cookie", "\(name)=\(token)")]
            XCTAssertEqual(server.send("GET", "/api/v1/apps", headers).status, status, name)
        }
    }

    func testPairingSetsTheCookieOfTheAddress() throws {
        let server = try TestServer()
        for (host, origin, start, end) in [
            (TestServer.local, "http://127.0.0.1:49210", "crossbar=", "; Path=/; Max-Age=34560000; HttpOnly; SameSite=Strict"),
            (TestServer.remote, "https://test-mac.example.ts.net:8443", "__Host-crossbar=",
             "; Path=/; Max-Age=34560000; HttpOnly; Secure; SameSite=Strict")
        ] {
            let code = server.code(canChange: false)
            let headers = [("host", host), ("origin", origin), ("user-agent", "Mozilla/5.0 (iPhone; CPU)")]
            let cookie = server.send("POST", "/api/v1/pair", headers, #"{"code":"\#(code)"}"#).header("set-cookie")
            XCTAssertTrue(cookie.hasPrefix(start) && cookie.hasSuffix(end), cookie)
            let token = cookie.dropFirst(start.count).dropLast(end.count)
            XCTAssertTrue(token.utf8.count == 64 && token.allSatisfy { "0123456789abcdef".contains($0) }, cookie)
        }
        let device = try XCTUnwrap(server.state.database.devices().last)
        XCTAssertEqual(device.name, "iPhone")
        XCTAssertFalse(device.canChange)
        XCTAssertEqual(device.createdAt, TestServer.now)
        let sent = server.sent()
        XCTAssertEqual(sent.first, json(#"{"type":"pairing","ended":"used"}"#))
        XCTAssertEqual((sent.dropFirst().first?["devices"] as? [Any])?.count, 2)
    }

    func testACodeEndsWhenItWasUsedExpiredOrGuessed() throws {
        let server = try TestServer()
        XCTAssertEqual(server.enter("7K3M-Q9TD").refusal, "410 no_code")
        var code = server.code(canChange: false)
        XCTAssertEqual(server.enter(code.lowercased().replacingOccurrences(of: "-", with: " ")).status, 200)
        XCTAssertEqual(server.enter(code).refusal, "410 no_code")

        code = server.code(canChange: false)
        for _ in 0..<4 {
            let got = server.enter("7K3M-Q9TD-1")
            XCTAssertEqual(got.refusal, "403 wrong_code")
            XCTAssertEqual(got.body["error"].text, "That code isn't right. Check it on your Mac.")
        }
        let got = server.enter("wrong")
        XCTAssertEqual(got.refusal, "410 no_code")
        XCTAssertEqual(got.body["error"].text, "This code no longer works. Create a new one on your Mac.")
        XCTAssertEqual(server.sent(), [json(#"{"type":"pairing","ended":"locked"}"#)])
        XCTAssertEqual(server.enter(code).refusal, "410 no_code")

        code = server.code(canChange: false)
        server.now += 600
        XCTAssertEqual(server.enter(code).refusal, "410 no_code")
        XCTAssertEqual(server.sent(), [json(#"{"type":"pairing","ended":"expired"}"#)])

        code = server.code(canChange: false)
        server.tell(#"{"type":"pair_cancel"}"#)
        XCTAssertEqual(server.sent(), [json(#"{"type":"pairing","ended":"cancelled"}"#)])
        XCTAssertEqual(server.enter(code).refusal, "410 no_code")

        _ = server.code(canChange: false)
        for body in ["", "{}", "[]", #"{"code":1}"#] {
            XCTAssertEqual(server.write("POST", "/api/v1/pair", "", body).refusal, "400 bad_request", body)
        }
        XCTAssertTrue(server.state.codes.isActive, "a body without a code is no try")
    }

    func testPairingAgainReplacesThePhone() throws {
        let server = try TestServer()
        let first = server.pair(canChange: false)
        var code = server.code(canChange: true)
        XCTAssertEqual(server.enter(code, first).body, json(#"{"can_change":true}"#))
        XCTAssertEqual(try server.state.database.devices().count, 1)
        XCTAssertEqual(server.get("/api/v1/apps", first).status, 401)
        code = server.code(canChange: true)
        _ = server.enter(code)
        XCTAssertEqual(try server.state.database.devices().count, 2)
    }

    func testRolesAndRemovalWorkAtOnce() throws {
        let server = try TestServer()
        let cookie = server.pair(canChange: false)
        let id = try XCTUnwrap(server.state.database.devices().last).id
        _ = server.sent()
        func wish() -> TestServer.Got { server.wish(TestServer.id, cookie, "codex", "codex:99aabbccddeeff00") }
        XCTAssertEqual(wish().refusal, "403 view_only")
        XCTAssertEqual(server.write("PUT", "/api/v1/changes/x", cookie, "").refusal, "403 view_only")
        XCTAssertEqual(server.get("/api/v1/changes/x", cookie).refusal, "404 not_found")
        XCTAssertEqual(server.write("POST", "/api/v1/limits/refresh?\(TestServer.seoul)", cookie, "").status, 202)
        XCTAssertEqual(server.get("/api/v1/apps", cookie).body["can_change"], false as NSNumber)
        _ = server.sent()

        server.tell(#"{"type":"device_role","id":"\#(id)","can_change":true}"#)
        XCTAssertEqual(server.sent().first?["devices"][0]["can_change"], true as NSNumber)
        XCTAssertEqual(server.get("/api/v1/apps", cookie).body["can_change"], true as NSNumber)
        XCTAssertEqual(wish().status, 202)
        _ = server.sent()

        server.tell(#"{"type":"device_remove","id":"\#(id)"}"#)
        XCTAssertEqual(server.sent(), [json(#"{"type":"devices","devices":[]}"#)])
        XCTAssertEqual(server.get("/api/v1/apps", cookie).refusal, "401 not_paired")
    }

    func testAPhoneInUseIsNotedEveryTenMinutes() throws {
        let server = try TestServer()
        let cookie = server.pair(canChange: false)
        _ = server.sent()
        server.now += 599
        _ = server.get("/api/v1/apps", cookie)
        XCTAssertTrue(server.sent().isEmpty)
        server.now += 1
        _ = server.get("/api/v1/apps", cookie)
        XCTAssertEqual(server.sent().first?["devices"][0]["last_seen_at"], (TestServer.now + 600) as NSNumber)
    }

    func testEveryAnswerHasTheSecurityHeaders() throws {
        let server = try TestServer()
        let cookie = server.pair(canChange: true)
        let answers = [
            server.get("/", ""),
            server.get("/nothing", ""),
            server.send("GET", "/", [("host", "evil.example")]),
            server.get("/api/v1/apps", ""),
            server.get("/api/v1/apps", cookie),
            TestServer.Got(reply: ServerState.refused(.tooLarge))
        ]
        for got in answers {
            XCTAssertEqual(got.header("x-content-type-options"), "nosniff")
            XCTAssertEqual(got.header("referrer-policy"), "no-referrer")
            XCTAssertEqual(got.header("x-frame-options"), "DENY")
            XCTAssertEqual(
                got.header("content-security-policy"),
                """
                default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; \
                font-src data:; connect-src 'self'; manifest-src 'self'; form-action 'self'; base-uri 'none'; \
                frame-ancestors 'none'
                """)
            XCTAssertFalse(got.reply.headers.fields.contains { $0.name.hasPrefix("access-control") })
        }
        XCTAssertEqual(answers[4].header("content-type"), "application/json; charset=utf-8")
        XCTAssertEqual(answers[4].header("cache-control"), "no-store")
    }

    func testFilesAreSentOnce() throws {
        let server = try TestServer()
        XCTAssertEqual(server.state.page.files.count, 8)
        for file in server.state.page.files {
            let got = server.get("\(file.path)?tab=accounts", "")
            XCTAssertEqual(got.status, 200)
            XCTAssertEqual(got.header("content-type"), file.kind)
            XCTAssertEqual(got.header("cache-control"), "no-cache")
            XCTAssertEqual(got.reply.body, file.content)
            let etag = got.header("etag")
            XCTAssertTrue(etag.utf8.count == 18 && etag.hasPrefix("\"") && etag.hasSuffix("\""), etag)
            for known in [etag, "\"other\", W/\(etag)", "*"] {
                let again = server.send("GET", file.path, [("host", TestServer.local), ("if-none-match", known)])
                XCTAssertEqual(again.status, 304)
                XCTAssertTrue(again.reply.body.isEmpty)
                XCTAssertEqual(again.header("etag"), etag)
            }
            let changed = server.send("GET", file.path, [("host", TestServer.local), ("if-none-match", "\"other\"")])
            XCTAssertEqual(changed.status, 200)
        }
    }

    /// A Kelvin sign and a Greek question mark equal `K` and `;` for Swift.
    func testOtherCharactersAreNotTakenForAscii() throws {
        let server = try TestServer()
        server.tell(#"{"type":"publish","origin":"https://k.ts.net"}"#)
        XCTAssertEqual(server.send("GET", "/", [("host", "k.ts.net")]).status, 200)
        XCTAssertEqual(server.send("GET", "/", [("host", "\u{212A}.ts.net")]).status, 403)
        let cookie = server.pair(canChange: false)
        XCTAssertEqual(server.get("/api/v1/apps", "a=b\u{37E} \(cookie)").status, 401)
    }

    func testBodiesAreCheckedBeforeTheyAreRead() throws {
        let server = try TestServer()
        func head(_ method: String, _ path: String, _ headers: [(String, String)]) -> RequestHead {
            RequestHead(method: method, target: path, headers: Headers(headers))
        }
        let page = [("host", TestServer.local), ("origin", "http://\(TestServer.local)")]
        XCTAssertEqual(
            try server.state.bodyLimit(head("POST", "/api/v1/pair", page)), BodyLimit(longest: 4096, within: .seconds(10)))
        XCTAssertThrowsError(try server.state.bodyLimit(head("PUT", "/api/v1/changes/x", page))) {
            XCTAssertEqual($0 as? Failure, .notPaired)
        }
        XCTAssertEqual(
            try server.state.bodyLimit(head("POST", "/api/v1/mac/pair", [("host", TestServer.local)])),
            BodyLimit(longest: 4096, within: .seconds(10), timeout: .requestTimeout))
        XCTAssertTrue(ServerState.isForNews(head("GET", "/api/v1/mac/updates", [])))
        XCTAssertFalse(ServerState.isForNews(head("PUT", "/api/v1/mac/updates", [])))
        XCTAssertFalse(ServerState.isForNews(head("GET", "/api/v1/mac/usage", [])))

        let token = Secret.token()
        let device = Device(id: "mac", name: "Other", mac: TestServer.id, createdAt: TestServer.now, lastSeenAt: TestServer.now)
        try server.state.database.add(device, tokenHash: Secret.hash(token))
        let mac = [("host", TestServer.local), ("authorization", "Bearer \(token)")]
        for path in ["/api/v1/mac/state", "/api/v1/mac/usage", "/api/v1/mac/sessions"] {
            let limit = try server.state.bodyLimit(head("PUT", path, mac))
            XCTAssertEqual(limit.longest, 2 * 1024 * 1024)
            XCTAssertEqual(limit.within, .seconds(60))
            XCTAssertEqual(limit.timeout.status, 408)
        }
        XCTAssertEqual(server.send("GET", "/api/v1/mac/updates", mac + [("origin", "x")]).refusal, "403 forbidden_origin")
        XCTAssertEqual(server.send("GET", "/api/v1/mac/updates", [("host", TestServer.local)]).refusal, "401 not_paired")
        XCTAssertEqual(try TestServer(macs: false).send("GET", "/api/v1/mac/updates", mac).refusal, "403 macs_off")
        XCTAssertEqual(try TestServer(phones: false).send("GET", "/", [("host", TestServer.local)]).refusal, "404 unknown_path")
    }
}
