import CrossBarMessages
import Foundation
import XCTest
@testable import CrossBarServer

/// What a paired phone gets.
final class RespondAnswersTests: XCTestCase {
    func testLimitsLookAsAgreed() throws {
        let server = try TestServer(empty: true)
        let cookie = server.pair(canChange: false)
        let path = "/api/v1/limits?\(TestServer.seoul)"
        XCTAssertEqual(server.get(path, cookie).body, json(#"{"refreshing":false,"accounts":[]}"#))

        for (time, used) in [(t("2026-12-27T00:00:00+09:00"), 25), (TestServer.now - 1, 31)] {
            server.tell(TestServer.limits
                .replacingOccurrences(of: "1798340400", with: "\(time)")
                .replacingOccurrences(of: #""used":31"#, with: #""used":\#(used)"#))
        }
        func resource(_ used: Int, _ rest: Int, _ utilization: String, _ resets: String, _ window: Int, _ more: String = "") -> String {
            #"{"kind":"consumption","unit":"percent","used":\#(used),"limit":100,"remaining":\#(rest),"#
                + #""utilization":\#(utilization),"resetsAt":"\#(resets)","windowSeconds":\#(window)\#(more)}"#
        }
        let session = resource(42, 58, "0.42", "2026-12-27T07:00:00.000Z", 18000)
        let weekly = resource(31, 69, "0.31", "2026-12-30T00:00:00.000Z", 604800, #","today_delta":6"#)
        XCTAssertEqual(server.get(path, cookie).body, json(#"""
            {"refreshing":false,"updated_at":"2026-12-27T03:00:01Z","accounts":[
              {"account_id":"claude:0123456789abcdef","provider_kind":"claude","provider_name":"Claude","display_name":"Work","plan":"Max",
               "fetched_at":"2026-12-27T03:00:00Z","stale":false,
               "resources":{"session":\#(session),"weekly":\#(weekly)}},
              {"account_id":"claude:fedcba9876543210","provider_kind":"claude","provider_name":"Claude","display_name":"Personal","stale":false,"problem":"Sign in again to read usage.","resources":{}},
              {"account_id":"openrouter:local-5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10-7d3c9a10-0000-4000-8000-000000000001","provider_kind":"openrouter","provider_name":"OpenRouter","display_name":"OpenRouter",
               "fetched_at":"2026-12-27T03:00:00Z","stale":false,
               "resources":{"balance":{"kind":"balance","unit":"usd","available":12.5}}}]}
            """#))
        server.now = 1_798_341_000
        XCTAssertEqual(server.get(path, cookie).body["accounts"][0]["stale"], false as NSNumber)
        server.now += 1
        XCTAssertEqual(server.get(path, cookie).body["accounts"][0]["stale"], true as NSNumber)
    }

    func testQueriesNeedAKnownZoneAndNamesOfSomeLength() throws {
        let server = try TestServer()
        let cookie = server.pair(canChange: false)
        let long = String(repeating: "a", count: 201)
        for path in [
            "/api/v1/limits",
            "/api/v1/limits?timezone=",
            "/api/v1/limits?timezone=Asia/Nowhere",
            "/api/v1/limits?timezone=%",
            "/api/v1/limits?timezone=%FF",
            "/api/v1/limits?xtimezone=UTC",
            "/api/v1/limits/burn-rate",
            "/api/v1/limits/history?account_id=a&resource=weekly",
            "/api/v1/limits/history?timezone=UTC&resource=weekly",
            "/api/v1/limits/history?timezone=UTC&account_id=a&resource=",
            "/api/v1/limits/history?timezone=UTC&account_id=\(long)&resource=weekly"
        ] {
            XCTAssertEqual(server.get(path, cookie).refusal, "400 bad_request", path)
        }
        XCTAssertEqual(server.write("POST", "/api/v1/limits/refresh", cookie, "").refusal, "400 bad_request")
        XCTAssertFalse(server.sent().contains { $0["type"].text == "request" })
        for zone in ["UTC", "Etc%2FGMT%2B9", "America/Argentina/Buenos_Aires"] {
            XCTAssertEqual(server.get("/api/v1/limits?a=b&timezone=\(zone)", cookie).status, 200, zone)
        }
        XCTAssertEqual(RequestHead(method: "GET", target: "/?a=1+2%2b%C3%A9", headers: Headers()).parameter("a"), "1 2+é")
    }

    func testHistoryAndBurnRateAnswer() throws {
        let server = try TestServer()
        let cookie = server.pair(canChange: false)
        func path(_ account: String) -> String {
            "/api/v1/limits/history?account_id=\(account)&resource=weekly&\(TestServer.seoul)&since=1"
        }
        let got = server.get(path("claude%3A0123456789abcdef"), cookie).body
        XCTAssertEqual(got["window_seconds"], 604800 as NSNumber)
        XCTAssertEqual(got["usage"].text, "unsupported")
        XCTAssertEqual((got["slots"] as? [Any])?.count, 56)
        XCTAssertEqual(got["windows"], json(#"""
            [{"start":"2026-12-23T09:00:00+09:00","resets_at":"2026-12-30T09:00:00+09:00","read_at":"2026-12-27T12:00:00+09:00","percent":31.0,"current":true}]
            """#))
        XCTAssertEqual(server.get(path("nobody"), cookie).body, json(#"{"window_seconds":0,"usage":"unsupported","slots":[],"windows":[]}"#))
        let rates = server.get("/api/v1/limits/burn-rate?\(TestServer.seoul)", cookie)
        XCTAssertEqual(rates.status, 200)
        XCTAssertEqual(rates.body, json(#"{"providers":[]}"#))
    }

    func testARefreshIsAskedForOnce() throws {
        let server = try TestServer()
        let cookie = server.pair(canChange: false)
        _ = server.sent()
        func refresh(_ status: Int, _ isRefreshing: Bool, line: UInt = #line) {
            let got = server.write("POST", "/api/v1/limits/refresh?\(TestServer.seoul)", cookie, "")
            XCTAssertEqual(String(got.header("set-cookie").prefix { $0 != ";" }), cookie, line: line)
            XCTAssertEqual((got.body["accounts"] as? [Any])?.count, 3, line: line)
            XCTAssertEqual(got.status, status, line: line)
            XCTAssertEqual(got.body["refreshing"], isRefreshing as NSNumber, line: line)
        }
        refresh(202, true)
        let request = try XCTUnwrap(server.sent().first)
        let id = request["id"].text
        XCTAssertEqual(request, json(#"{"type":"request","id":"\#(id)","kind":"refresh","expires_at":\#(TestServer.now + 30)}"#))
        refresh(202, true)
        server.tell(#"{"type":"started","id":"\#(id)"}"#)
        server.now += 10
        server.tell(#"{"type":"result","id":"\#(id)","status":"done"}"#)
        refresh(200, false)
        XCTAssertTrue(server.sent().isEmpty, "nothing is asked")
        XCTAssertEqual(server.get("/api/v1/limits?\(TestServer.seoul)", cookie).body["refreshing"], false as NSNumber)
        server.now += 20
        refresh(202, true)
        XCTAssertEqual(server.sent().count, 1)
    }

    func testAppsLookAsAgreed() throws {
        let server = try TestServer(empty: true)
        let cookie = server.pair(canChange: true)
        XCTAssertEqual(server.get("/api/v1/apps", cookie).body, json(#"{"can_change":true,"macs":[]}"#))
        server.tell(TestServer.limits)
        server.tell(TestServer.seats)
        XCTAssertEqual(server.get("/api/v1/apps", cookie).body, json(#"""
            {"can_change":true,"macs":[{"id":"\#(TestServer.mac)","name":"Test Mac","online":true,"apps":[
              {"app":"claudeApp","name":"Claude Desktop","presence":"inUse","effect":"restartsApp","accounts":[
                 {"account_id":"claude:0123456789abcdef","name":"Work","in_use":true,"state":"ready"},
                 {"account_id":"claude:fedcba9876543210","name":"Personal","in_use":false,"state":"ready"}]},
              {"app":"claudeCode","name":"Claude CLI","presence":"inUse","effect":"immediate","accounts":[
                 {"account_id":"claude:0123456789abcdef","name":"Work","in_use":true,"state":"ready"},
                 {"account_id":"claude:fedcba9876543210","name":"Personal","in_use":false,"state":"ended"}]},
              {"app":"codex","name":"Codex","presence":"inUse","effect":"restartsApp","changing_to":"codex:00112233445566aa","problem":"The last account change didn't finish.","accounts":[
                 {"account_id":"codex:00112233445566aa","name":"Account 00112233","in_use":true,"state":"ready"},
                 {"account_id":"codex:99aabbccddeeff00","name":"Account 99aabbcc","in_use":false,"state":"ready"}]}]}]}
            """#))
    }

    func testAccountsOfAnAppFollowCrossBarsOrder() throws {
        let server = try TestServer(empty: true)
        let accounts = [("claude:c", "C"), ("claude:local-1", "Local"), ("claude:a", "A"), ("claude:c", "C again"), ("claude:b", "B")]
            .map { #"{"key":"\#($0.0)","provider":"claude","provider_name":"Claude","name":"\#($0.1)","resources":{}}"# }
        server.tell(#"{"type":"limits","accounts":[\#(accounts.joined(separator: ","))]}"#)
        server.tell(
            #"{"type":"seats","apps":[{"app":"claudeApp","presence":"unused","current":["claude:z"],"ready":["claude:y","claude:b","claude:z"],"effect":"restartsApp"}]}"#)
        let cookie = server.pair(canChange: false)
        let got = server.get("/api/v1/apps", cookie).body["macs"][0]["apps"][0]["accounts"] as? [NSObject] ?? []
        XCTAssertEqual(
            got.map { "\($0["name"].text) \($0["state"].text)" },
            ["B ready", "Account y ready", "Account z ready", "C not_signed_in", "A not_signed_in"])
    }

    func testAChangeIsSentOnceAndFollowed() throws {
        let server = try TestServer()
        let cookie = server.pair(canChange: true)
        _ = server.sent()
        let id = TestServer.id
        let path = "/api/v1/changes/\(id)"
        let wish = #""mac":"\#(TestServer.mac)","app":"claudeApp","account_id":"claude:fedcba9876543210""#
        let body = "{\(wish),\"confirmed_sessions\":2}"
        let got = server.write("PUT", path, cookie, body)
        XCTAssertEqual(got.status, 202)
        XCTAssertEqual(got.body, json(#"{"id":"\#(id)",\#(wish),"state":"waiting"}"#))
        XCTAssertEqual(server.sent(), [json(#"""
            {"type":"request","id":"\#(id)","kind":"change","expires_at":\#(TestServer.now + 30),"app":"claudeApp",
             "account":"claude:fedcba9876543210","confirmed_sessions":2}
            """#)])
        server.tell(#"{"type":"started","id":"\#(id)"}"#)
        let again = server.write("PUT", path, cookie, body)
        XCTAssertEqual(again.status, 200)
        XCTAssertEqual(again.body["state"].text, "running")
        XCTAssertEqual(server.wish(id, cookie, "claudeApp", "claude:fedcba9876543210").refusal, "409 id_reused")
        XCTAssertEqual(server.wish(id, cookie, "word", "claude:fedcba9876543210").refusal, "409 id_reused")
        let second = "4a1d1f0e-7f8b-4b53-9a43-1c9a4c0e2b02"
        XCTAssertEqual(server.wish(second, cookie, "claudeApp", "claude:0123456789abcdef").refusal, "409 busy")
        XCTAssertEqual(server.wish(second, cookie, "codex", "codex:99aabbccddeeff00").status, 202)
        XCTAssertEqual(server.sent().count, 1, "only the other app's change is sent")

        server.tell(#"{"type":"result","id":"\#(id)","status":"needs_confirmation","sessions":2,"title":"Change Claude to Personal?","message":"Claude will quit and reopen. 2 Code sessions in it will stop.","confirm":"Quit and Reopen"}"#)
        XCTAssertEqual(server.get(path, cookie).body, json(#"""
            {"id":"\#(id)",\#(wish),"state":"needs_confirmation","sessions":2,"title":"Change Claude to Personal?",
             "message":"Claude will quit and reopen. 2 Code sessions in it will stop.","confirm":"Quit and Reopen"}
            """#))
    }

    func testAChangeCanExpireEndUnknownOrBeAnsweredLate() throws {
        let server = try TestServer()
        let cookie = server.pair(canChange: true)
        let id = TestServer.id
        func state() -> String { server.get("/api/v1/changes/\(id)", cookie).body["state"].text }
        func wish() -> TestServer.Got { server.wish(id, cookie, "codex", "codex:99aabbccddeeff00") }
        XCTAssertEqual(wish().status, 202)
        server.now += 32
        XCTAssertEqual(state(), "expired")
        server.tell(#"{"type":"started","id":"\#(id)"}"#)
        server.now += 180
        XCTAssertEqual(state(), "unknown")
        _ = server.sent()
        XCTAssertEqual(wish().status, 200, "the same id never runs twice")
        XCTAssertEqual(server.sent().count, 0)
        server.tell(#"{"type":"result","id":"\#(id)","status":"done"}"#)
        XCTAssertEqual(state(), "done")
        server.now += 600
        XCTAssertEqual(server.get("/api/v1/changes/\(id)", cookie).refusal, "404 not_found")
    }

    func testChangesThatCannotStart() throws {
        let server = try TestServer(empty: true)
        let cookie = server.pair(canChange: true)
        let id = TestServer.id
        XCTAssertEqual(server.wish(id, cookie, "codex", "codex:99aabbccddeeff00").refusal, "503 starting")
        XCTAssertEqual(server.wish(id, cookie, "word", "codex:99aabbccddeeff00").refusal, "503 starting")
        server.tell(TestServer.seats)
        let good = #"{"mac":"\#(TestServer.mac)","app":"codex","account_id":"codex:99aabbccddeeff00"}"#
        for (changeID, body) in [
            ("x", good), ("4A1D1F0E-7F8B-4B53-9A43-1C9A4C0E2B01", good), (id, ""), (id, "{}"),
            (id, #"{"mac":"m","app":"codex","account_id":"a","confirmed_sessions":-1}"#),
            (id, #"{"mac":"m","app":"codex","account_id":"a","confirmed_sessions":1.5}"#)
        ] {
            let got = server.write("PUT", "/api/v1/changes/\(changeID)", cookie, body)
            XCTAssertEqual(got.refusal, "400 bad_request", "\(changeID) \(body)")
        }
        XCTAssertEqual(server.wish(id, cookie, "word", "codex:99aabbccddeeff00").refusal, "404 not_found")
        let elsewhere = good.replacingOccurrences(of: TestServer.mac, with: "other")
        XCTAssertEqual(server.write("PUT", "/api/v1/changes/\(id)", cookie, elsewhere).refusal, "404 not_found")
        let got = server.wish(id, cookie, "claudeCode", "claude:fedcba9876543210")
        XCTAssertEqual(got.refusal, "422 not_ready")
        XCTAssertEqual(got.body["error"].text, "Sign in to this account on your Mac first.")
    }

    func testDatabaseErrorsGiveNothingAway() throws {
        let server = try TestServer()
        let cookie = server.pair(canChange: true)
        try server.state.database.connection.script("DROP TABLE sample")
        let got = server.get("/api/v1/limits?\(TestServer.seoul)", cookie)
        XCTAssertEqual(got.status, 500)
        XCTAssertEqual(got.body, json(#"{"error":"Something went wrong.","code":"internal"}"#))
    }
}
