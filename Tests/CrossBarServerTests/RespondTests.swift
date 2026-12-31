import CrossBarMessages
import Foundation
import XCTest
@testable import CrossBarServer

/// The checks that every request passes.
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
            server.tell(#"{"type":"publish","origin":"\#(origin)","owner":"\#(TestServer.owner)"}"#)
            for host in ["a.ts.net", "a.ts.net:443"] {
                XCTAssertEqual(server.send("GET", "/", [("host", host)]).status, 200)
                for from in ["https://a.ts.net", "https://a.ts.net:443"] {
                    let headers = [("host", host), ("origin", from), ("tailscale-user-login", TestServer.owner)]
                    let got = server.send("PUT", "/api/v1/changes/x", headers, "{}")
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
            ("POST", "/"), ("OPTIONS", "/"), ("OPTIONS", "/api/v1/limits"),
            ("HEAD", "/api/v1/limits/refresh"), ("POST", "/api/v1/changes/a"), ("DELETE", "/api/v1/apps"), ("get", "/")
        ] {
            XCTAssertEqual(refusal(method, path), "405 method_not_allowed", "\(method) \(path)")
        }
        XCTAssertEqual(refusal("OPTIONS", "*"), "404 unknown_path")
        XCTAssertEqual(server.send("GET", "/app.js#a?b", [("host", TestServer.local)]).status, 200)
    }

    func testOnlyThePageItselfCanWrite() throws {
        let server = try TestServer()
        func put(_ headers: [(String, String)]) -> String {
            server.send("PUT", "/api/v1/changes/x", headers + [("tailscale-user-login", TestServer.owner)], "{}").refusal
        }
        let forbidden = "403 forbidden_origin"
        for origin in [
            "https://evil.example", "null", "", "http://127.0.0.1:1", "https://127.0.0.1:49210", "http://localhost:49210",
            "http://127.0.0.1:49210/", "https://test-mac.example.ts.net:8443"
        ] {
            XCTAssertEqual(put([("host", TestServer.local), ("origin", origin)]), forbidden, origin)
        }
        for origin in [
            "https://test-mac.example.ts.net", "https://test-mac.example.ts.net:10443", "http://test-mac.example.ts.net:8443",
            "http://127.0.0.1:49210"
        ] {
            XCTAssertEqual(put([("host", TestServer.remote), ("origin", origin)]), forbidden, origin)
        }
        XCTAssertEqual(put([("host", TestServer.local)]), forbidden)
        let two = [("host", TestServer.local), ("origin", "http://127.0.0.1:49210"), ("origin", "https://evil.example")]
        XCTAssertEqual(put(two), forbidden)
        for (host, origin) in [
            (TestServer.local, "http://127.0.0.1:49210"), ("localhost:49210", "http://localhost:49210"),
            (TestServer.remote, "https://test-mac.example.ts.net:8443")
        ] {
            XCTAssertEqual(put([("host", host), ("origin", origin)]), "400 bad_request")
        }
    }

    func testOtherSitesCannotReadTheApi() throws {
        let server = try TestServer()
        for (site, status) in [("same-origin", 200), ("same-site", 403), ("cross-site", 403), ("none", 403)] {
            let headers = [("host", TestServer.local), ("tailscale-user-login", TestServer.owner), ("sec-fetch-site", site)]
            XCTAssertEqual(server.send("GET", "/api/v1/apps", headers).status, status, site)
            XCTAssertEqual(server.send("GET", "/", headers).status, 200, "a link to the page works")
        }
    }

    func testTheApiNeedsTheLoginOfTheMacsUser() throws {
        let server = try TestServer()
        let paths = [
            "/api/v1/limits", "/api/v1/limits/history", "/api/v1/limits/burn-rate", "/api/v1/usage", "/api/v1/apps",
            "/api/v1/changes/x"
        ]
        for path in paths {
            for login in ["", TestServer.friend, "me@example.co", "xme@example.com"] {
                XCTAssertEqual(server.get(path, login).refusal, "403 not_allowed", "\(path) \(login)")
            }
        }
        XCTAssertEqual(server.write("POST", "/api/v1/limits/refresh", "", "").refusal, "403 not_allowed")
        XCTAssertEqual(server.write("PUT", "/api/v1/changes/x", "", "").refusal, "403 not_allowed")
        for login in [TestServer.owner, "Me@Example.com"] {
            XCTAssertEqual(server.get("/api/v1/apps", login).body["can_change"], true as NSNumber, login)
        }
        let remote = [("host", TestServer.remote), ("tailscale-user-login", TestServer.owner)]
        XCTAssertEqual(server.send("GET", "/api/v1/apps", remote).status, 200)
        // Whoever passed the request on could read two of them differently.
        let two = remote + [("tailscale-user-login", TestServer.friend)]
        XCTAssertEqual(server.send("GET", "/api/v1/apps", two).refusal, "403 not_allowed")
        server.tell(#"{"type":"publish","origin":"https://\#(TestServer.remote)"}"#)
        XCTAssertEqual(server.get("/api/v1/apps", TestServer.owner).refusal, "403 not_allowed", "the Mac has no user")
    }

    func testOthersOnlyLookAndOnlyWhileLet() throws {
        let server = try TestServer()
        let friend = server.guest()
        _ = server.sent()
        XCTAssertEqual(server.wish(TestServer.id, friend, "codex", "codex:99aabbccddeeff00").refusal, "403 view_only")
        XCTAssertEqual(server.write("PUT", "/api/v1/changes/x", friend, "").refusal, "403 view_only")
        XCTAssertEqual(server.get("/api/v1/changes/x", friend).refusal, "404 not_found")
        XCTAssertEqual(server.write("POST", "/api/v1/limits/refresh?\(TestServer.seoul)", friend, "").status, 202)
        XCTAssertEqual(server.get("/api/v1/apps", friend).body["can_change"], false as NSNumber)
        XCTAssertEqual(server.get("/api/v1/apps", "").refusal, "403 not_allowed", "a tagged device, or the internet")
        XCTAssertEqual(server.wish(TestServer.id, TestServer.owner, "codex", "codex:99aabbccddeeff00").status, 202)

        server.tell(#"{"type":"guest_views","allowed":false}"#)
        XCTAssertEqual(server.get("/api/v1/apps", friend).refusal, "403 not_allowed")
    }

    func testBrowsersPairedByAnEarlierVersionAreForgotten() throws {
        let server = try TestServer()
        try server.state.database.connection.run(
            "INSERT INTO device(id, name, token_hash, role, created_at, last_seen_at) VALUES ('p', 'iPhone', x'01', 'view', 1, 1)")
        try server.state.database.removePairedBrowsers()
        XCTAssertEqual(try server.state.database.devices(), [])
    }

    func testEveryAnswerHasTheSecurityHeaders() throws {
        let server = try TestServer()
        let answers = [
            server.get("/", ""),
            server.get("/nothing", ""),
            server.send("GET", "/", [("host", "evil.example")]),
            server.get("/api/v1/apps", ""),
            server.get("/api/v1/apps", TestServer.owner),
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
        XCTAssertEqual(server.get("/api/v1/apps", "\(TestServer.owner)\u{37E}").status, 403)
    }

    func testBodiesAreCheckedBeforeTheyAreRead() throws {
        let server = try TestServer()
        func head(_ method: String, _ path: String, _ headers: [(String, String)]) -> RequestHead {
            RequestHead(method: method, target: path, headers: Headers(headers))
        }
        let page = [("host", TestServer.local), ("origin", "http://\(TestServer.local)")]
        let owner = page + [("tailscale-user-login", TestServer.owner)]
        XCTAssertEqual(
            try server.state.bodyLimit(head("PUT", "/api/v1/changes/x", owner)), BodyLimit(longest: 4096, within: .seconds(10)))
        XCTAssertThrowsError(try server.state.bodyLimit(head("PUT", "/api/v1/changes/x", page))) {
            XCTAssertEqual($0 as? Failure, .notAllowed)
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
