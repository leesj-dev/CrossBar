import CrossBarLinkLines
import CrossBarMessages
import Foundation
import Synchronization
import XCTest
@testable import CrossBarServer

/// The whole server, over real sockets on 127.0.0.1.
final class LocalServerTests: XCTestCase {
    private static let owner = "me@example.com"

    private static let mac = TestServer.mac
    private static let id = TestServer.id

    // MARK: Start and stop

    func testTakingOverFollowsMessagesAndReturnsErrors() async throws {
        let folder = try temporaryFolder().appendingPathComponent("Server")
        let running = try await Running.start(folder, phone: false)
        let server = running.server
        let id = "9c2f6f0e-1111-4c55-8a7b-0d5c1c1f2a11"
        let token = try await server.beginTakingOver(id: id, name: "Mini")
        XCTAssertFalse(token.isEmpty)
        server.send(.rename(mac: id, "Desk", namedAt: nil))
        do {
            try await server.takePage(Data("{}".utf8), firstFrom: id)
            XCTFail("accepted an unreadable archive")
        } catch {
            XCTAssertEqual(error as? Failure, .badRequest)
        }
        let page = try HubArchive(phone: false).reply().body
        try await server.takePage(page, firstFrom: id)
        let device = try XCTUnwrap(Database(folder: folder).device(tokenHash: Secret.hash(token)))
        XCTAssertEqual(device.name, "Desk")
        XCTAssertFalse(device.came)
        let db = try Database(folder: folder).connection
        try db.script("CREATE TRIGGER fail BEFORE DELETE ON device BEGIN SELECT RAISE(ABORT, 'full'); END")
        do {
            try await server.stopTakingOver()
            XCTFail("ignored a database error")
        } catch {
            XCTAssertEqual(error.localizedDescription, (error as? SQLiteError)?.description)
        }
        try db.script("DROP TRIGGER fail")
        try await server.stopTakingOver()
        await server.stop()
        XCTAssertTrue(try Database(folder: folder).devices().isEmpty)
        do {
            try await server.stopTakingOver()
            XCTFail("a stopped server accepted a call")
        } catch {
            XCTAssertEqual(error as? Failure, .starting)
        }
    }

    func testStopEndsItAlsoWithAnOpenConnection() async throws {
        let folder = try temporaryFolder().appendingPathComponent("Server")
        let server = try await Running.start(folder, phone: true)
        let open = try Client(server.port)
        open.write("PUT /api/v1/changes/x HTTP/1.1\r\n")
        try await Task.sleep(for: .milliseconds(50))
        let port = server.port
        await server.server.stop()
        XCTAssertEqual(open.readToEnd(), "")
        XCTAssertThrowsError(try Client(port))
        let rest = await server.events.finished()
        XCTAssertTrue(rest)
        // Twice does nothing more.
        await server.server.stop()

        let recorder = try await Running.start(folder, phone: false)
        XCTAssertEqual(recorder.port, 0)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recorder.events.waiting, 0)
        await recorder.server.stop()
    }

    func testStopBeforeAndDuringStart() async throws {
        let folder = try temporaryFolder()
        let never = Running.make(folder)
        await never.server.stop()
        try await never.server.start(Running.hello(phone: true))
        let nothing = await never.events.finished()
        XCTAssertTrue(nothing)

        let first = try await Running.start(folder, phone: false)
        var timing = Running.timing
        timing.lockPause = .milliseconds(100)
        let second = Running.make(folder, timing: timing)
        let starting = Task { try await second.server.start(Running.hello(phone: false)) }
        try await Task.sleep(for: .milliseconds(150))
        let start = ContinuousClock.now
        await second.server.stop()
        try await starting.value
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
        let silent = await second.events.finished()
        XCTAssertTrue(silent)
        await first.server.stop()
    }

    func testTheLockIsHeldByOneServer() async throws {
        let folder = try temporaryFolder()
        let first = try await Running.start(folder, phone: false)
        var timing = Running.timing
        timing.lockTries = 3
        let refused = Running.make(folder, timing: timing)
        await assertFails(refused, .locked)

        // An update starts the new one while the old one is ending.
        let next = Running.make(folder)
        var greeting = Running.hello(phone: false)
        greeting.appVersion = "1.2.3"
        let starting = Task { [greeting] in try await next.server.start(greeting) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(next.events.waiting, 0)
        await first.server.stop()
        try await starting.value
        let ready = await next.events.next("ready")
        XCTAssertEqual(ready["protocol"], json("1"))
        XCTAssertEqual(ready["version"].text, greeting.appVersion)
        XCTAssertTrue(next.log.text.contains("version \(greeting.appVersion)"))
        await next.server.stop()
    }

    func testARestartOnTheSameFolder() async throws {
        let folder = try temporaryFolder()
        for _ in 0..<3 {
            let server = try await Running.start(folder, phone: true)
            XCTAssertEqual(Client.status(server.get("/")), 200)
            await server.server.stop()
        }
    }

    func testItSaysWhyItCannotStart() async throws {
        let temp = try temporaryFolder()
        let folder = temp.appendingPathComponent("Server")
        await (try await Running.start(folder, phone: false)).server.stop()

        let database = folder.appendingPathComponent("crossbar.db")
        try SQLite(path: database.path).script("PRAGMA user_version = 99")
        await assertFails(Running.make(folder), .newerDatabase)

        try FileManager.default.removeItem(at: database)
        try Data("this is not a database, only a text of some length".utf8).write(to: database)
        let broken = Running.make(folder)
        do {
            try await broken.server.start(Running.hello(phone: false))
            XCTFail("it started")
        } catch ServerFailure.unreadableData {
        } catch { XCTFail("\(error)") }

        let link = temp.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        do {
            try await Running.make(link).server.start(Running.hello(phone: false))
            XCTFail("it started")
        } catch ServerFailure.unreadableData {
        } catch { XCTFail("\(error)") }
    }

    func testPhonesNeedTheFilesOfThePage() async throws {
        let folder = try temporaryFolder()
        let server = Running.make(folder, usesPlaceholders: false)
        await assertFails(server, .missingPage)
        let ended = await server.events.finished()
        XCTAssertTrue(ended)
        // It left nothing behind.
        let recorder = Running.make(folder, usesPlaceholders: false)
        try await recorder.server.start(Running.hello(phone: false))
        await recorder.server.stop()
    }

    // MARK: Over the wire

    func testRequestsOverTheWire() async throws {
        let server = try await Running.start(try temporaryFolder(), phone: true)
        for path in ["/", "/api/v1/limits"] {
            let answer = server.send("GET \(path) HTTP/1.1\r\nHost: evil.example")
            XCTAssertEqual(Client.refusal(answer), "403 forbidden_host")
        }
        let otherPort = server.port &+ 1
        for origin in ["", "\r\nOrigin: https://evil.example", "\r\nOrigin: http://127.0.0.1:\(otherPort)"] {
            let answer = server.send("PUT /api/v1/changes/x HTTP/1.1\r\nTailscale-User-Login: me@example.com\r\nHost: $HOST\(origin)", "{}")
            XCTAssertEqual(Client.refusal(answer), "403 forbidden_origin", origin)
        }
        let sameSite = "PUT /api/v1/changes/x HTTP/1.1\r\nTailscale-User-Login: me@example.com"
            + "\r\nHost: $HOST\r\nOrigin: http://$HOST\r\nSec-Fetch-Site: same-site"
        XCTAssertEqual(Client.refusal(server.send(sameSite, "{}")), "403 forbidden_origin")

        // The refusal arrives although nobody reads the body, also when that comes late.
        let late = try Client(server.port)
        late.write("PUT /api/v1/changes/x HTTP/1.1\r\nTailscale-User-Login: me@example.com\r\nHost: \(server.host)\r\nContent-Length: 2\r\n\r\n")
        try await Task.sleep(for: .milliseconds(50))
        late.write("{}")
        XCTAssertEqual(Client.refusal(late.readToEnd()), "403 forbidden_origin")

        let page = server.get("/")
        let head = server.send("HEAD / HTTP/1.1\r\nHost: $HOST")
        func withoutDate(_ head: String) -> [String] { head.components(separatedBy: "\r\n").filter { !$0.hasPrefix("date") } }
        let parts = page.components(separatedBy: "\r\n\r\n")
        XCTAssertEqual(parts.count, 2)
        XCTAssertFalse(parts.last?.isEmpty ?? true)
        XCTAssertEqual(withoutDate(head), withoutDate(parts[0] + "\r\n\r\n"))

        func big(_ length: Int) -> String { "{\"code\":\"\(String(repeating: "x", count: length - 11))\"}" }
        XCTAssertEqual(Client.refusal(server.write("PUT /api/v1/changes/x", Self.owner, big(4096))), "400 bad_request")
        XCTAssertEqual(Client.refusal(server.write("PUT /api/v1/changes/x", Self.owner, big(4097))), "413 too_large")

        let refresh = "POST /api/v1/limits/refresh?timezone=UTC"
        XCTAssertEqual(Client.refusal(server.write(refresh, "", "")), "403 not_allowed")
        XCTAssertEqual(Client.status(server.write(refresh, Self.owner, "")), 202)
        let request = await server.events.next("request")
        XCTAssertEqual(request["kind"].text, "refresh")
        await server.server.stop()
    }

    func testEveryAnswerSaysItsLengthAndClosesTheConnection() async throws {
        let server = try await Running.start(try temporaryFolder(), phone: true)
        // A second request on the same connection gets nothing.
        let client = try Client(server.port)
        let request = "GET / HTTP/1.1\r\nHost: \(server.host)\r\n\r\n"
        client.write(request + request)
        let answer = client.readToEnd()
        XCTAssertEqual(answer.components(separatedBy: "HTTP/1.1 ").count, 2)
        XCTAssertTrue(answer.contains("\r\nconnection: close\r\n"), answer)
        let body = answer.components(separatedBy: "\r\n\r\n").last ?? ""
        XCTAssertTrue(answer.contains("\r\ncontent-length: \(body.utf8.count)\r\n"), answer)

        let etag = answer.components(separatedBy: "\r\netag: ").last?.components(separatedBy: "\r\n").first ?? ""
        let known = server.send("GET / HTTP/1.1\r\nHost: $HOST\r\nIf-None-Match: \(etag)")
        XCTAssertEqual(Client.status(known), 304)
        XCTAssertTrue(known.hasSuffix("\r\n\r\n"), known)
        XCTAssertFalse(known.contains("content-length"), known)
        await server.server.stop()
    }

    func testABodyIsAskedForWhenTheClientWaits() async throws {
        let server = try await Running.start(try temporaryFolder(), phone: true)
        let client = try Client(server.port)
        client.write(
            "PUT /api/v1/changes/x HTTP/1.1\r\nTailscale-User-Login: me@example.com\r\nHost: \(server.host)\r\nOrigin: http://\(server.host)\r\n"
                + "Expect: 100-continue\r\nContent-Length: 13\r\n\r\n")
        XCTAssertEqual(client.readSome(), "HTTP/1.1 100 Continue\r\n\r\n")
        client.write(#"{"code":"no"}"#)
        XCTAssertEqual(Client.refusal(client.readToEnd()), "400 bad_request")
        await server.server.stop()
    }

    func testBrokenRequestsGetNothingOrA400() async throws {
        let server = try await Running.start(try temporaryFolder(), phone: true)
        let host = server.host
        for broken in [
            "nonsense\r\n\r\n",
            "GET / HTTP/9.9\r\nHost: \(host)\r\n\r\n",
            "PUT /api/v1/changes/x HTTP/1.1\r\nTailscale-User-Login: me@example.com\r\nHost: \(host)\r\nContent-Length: 2\r\nContent-Length: 3\r\n\r\n{}",
            "PUT /api/v1/changes/x HTTP/1.1\r\nTailscale-User-Login: me@example.com\r\nHost: \(host)\r\nContent-Length: -1\r\n\r\n",
            "PUT /api/v1/changes/x HTTP/1.1\r\nTailscale-User-Login: me@example.com"
                + "\r\nHost: \(host)\r\nOrigin: http://\(host)\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n",
            "GET / HTTP/1.1\r\nHost: \(host)\r\nCookie: \(String(repeating: "a", count: 100_000))\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: \(host)\r\n" + String(repeating: "X-More: 1\r\n", count: 200) + "\r\n"
        ] {
            let client = try Client(server.port)
            client.write(broken)
            let answer = client.readToEnd()
            XCTAssertTrue(answer.isEmpty || Client.status(answer) == 400, "\(broken.prefix(60)): \(answer)")
        }
        // Two of a field both arrive, so neither counts.
        let twice = server.send("GET / HTTP/1.1\r\nHost: $HOST\r\nHost: $HOST")
        XCTAssertEqual(Client.refusal(twice), "403 forbidden_host")
        // Clients that leave early leave nothing behind.
        let cutOff = "PUT /api/v1/changes/x HTTP/1.1\r\nTailscale-User-Login: me@example.com\r\nHost: \(host)\r\nContent-Length: 9\r\n\r\n{"
        for start in ["", "GET / HT", cutOff, "GET / HTTP/1.1\r\n\r\n"] {
            for _ in 0..<20 {
                let client = try Client(server.port)
                client.write(start)
                client.close()
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(Client.status(server.get("/")), 200)
        await server.server.stop()
    }

    func testSlowMacReportCanBeRetried() async throws {
        let server = try await Running.start(try temporaryFolder(), phone: false, macs: true)
        let (token, _) = try await server.connectMac()
        let client = try Client(server.port)
        client.write("PUT /api/v1/mac/usage HTTP/1.1\r\nHost: \(server.host)\r\nAuthorization: Bearer \(token)\r\nContent-Length: 9\r\n\r\n{")
        XCTAssertEqual(Client.refusal(client.readToEnd()), "408 request_timeout")
        await server.server.stop()
    }

    func testSlowAndManyConnectionsAreClosed() async throws {
        let server = try await Running.start(try temporaryFolder(), phone: true)
        let start = ContinuousClock.now
        let slowBody = try Client(server.port)
        slowBody.write(
            "PUT /api/v1/changes/x HTTP/1.1\r\nTailscale-User-Login: me@example.com"
                + "\r\nHost: \(server.host)\r\nOrigin: http://\(server.host)\r\nContent-Length: 9\r\n\r\n{")
        let slowHeads = try (0..<31).map { _ in try Client(server.port) }
        slowHeads[0].write("GET / HTTP/1.1\r\n")
        // All places are taken now.
        let late = try Client(server.port)
        late.write("GET / HTTP/1.1\r\nHost: \(server.host)\r\n\r\n")
        XCTAssertEqual(late.readToEnd(), "")
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(700))

        XCTAssertEqual(Client.refusal(slowBody.readToEnd()), "400 bad_request")
        for client in slowHeads {
            let answer = client.readToEnd()
            XCTAssertFalse(answer.contains("200"), answer)
        }
        let took = ContinuousClock.now - start
        XCTAssertGreaterThan(took, .milliseconds(900))
        XCTAssertLessThan(took, .seconds(3))
        XCTAssertEqual(Client.status(server.get("/")), 200, "the places are free again")
        await server.server.stop()
    }

    func testARefusedBodyIsReadOnlySoFar() async throws {
        let server = try await Running.start(try temporaryFolder(), phone: true)
        let start = ContinuousClock.now
        // Announced, but it never comes.
        let silent = try Client(server.port)
        silent.write("PUT /api/v1/changes/x HTTP/1.1\r\nHost: evil.example\r\nContent-Length: 100\r\n\r\n")
        XCTAssertEqual(Client.refusal(silent.readToEnd()), "403 forbidden_host")
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
        // More than is read of it.
        let large = try Client(server.port)
        large.write("PUT /api/v1/changes/x HTTP/1.1\r\nHost: evil.example\r\nContent-Length: 1000000\r\n\r\n")
        large.write(String(repeating: "x", count: 70_000))
        XCTAssertEqual(Client.refusal(large.readToEnd()), "403 forbidden_host")
        await server.server.stop()
    }

    // MARK: With phones and Macs

    func testAChangeFromThePageToTheAppAndBack() async throws {
        let temp = try temporaryFolder()
        let server = try await Running.start(temp, phone: true)
        try server.tell(
            """
            {"type":"limits","accounts":[
             {"key":"claude:0123456789abcdef","provider":"claude","provider_name":"Claude","name":"Secret Name","fetched_at":1798340400,
              "problem":"Secret problem.","resources":{"weekly":{"kind":"consumption","unit":"percent","used":31,"limit":100}}}]}
            """)
        try server.tell(
            """
            {"type":"seats","apps":[
             {"app":"claudeCode","presence":"inUse","current":[],"ready":["claude:0123456789abcdef"],"effect":"immediate"}]}
            """)
        let path = "/api/v1/changes/\(Self.id)"
        let wish = #"{"mac":"\#(Self.mac)","app":"claudeCode","account_id":"claude:0123456789abcdef"}"#
        // The messages before are handled first, but on a busy Mac perhaps after this request.
        var sent = ""
        for _ in 0..<100 {
            sent = server.write("PUT \(path)", Self.owner, wish)
            if Client.status(sent) != 503 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(Client.status(sent), 202, sent)
        let request = await server.events.next("request")
        XCTAssertEqual(request["id"].text, Self.id)
        XCTAssertEqual(request["account"].text, "claude:0123456789abcdef")
        try server.tell(#"{"type":"started","id":"\#(Self.id)"}"#)
        try server.tell(#"{"type":"result","id":"\#(Self.id)","status":"failed","message":"Secret message."}"#)
        var change = NSObject()
        for _ in 0..<100 {
            change = Client.body(server.get(path, Self.owner))
            if change["state"].text == "failed" { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(change["message"].text, "Secret message.")

        try server.tell(#"{"type":"device_remove","id":"none"}"#)
        _ = await server.events.next("devices")
        let port = String(server.port)
        await server.server.stop()

        let log = server.log.text
        for expected in ["version \(Running.hello(phone: true).appVersion)", "listening", "Failed"] {
            XCTAssertTrue(log.contains(expected), "\(expected) is missing in: \(log)")
        }
        for secret in ["Secret", "0123456789abcdef", "Test Mac", Self.owner, port, "127.0.0.1", temp.path] {
            XCTAssertFalse(log.contains(secret), "the log has \(secret): \(log)")
        }
    }

    func testHistoryOutlivesARestart() async throws {
        let folder = try temporaryFolder()
        var server = try await Running.start(folder, phone: true)
        try server.tell(
            """
            {"type":"limits","accounts":[
             {"key":"claude:a","provider":"claude","provider_name":"Claude","name":"Work","fetched_at":1797033600,
              "resources":{"weekly":{"kind":"consumption","unit":"percent","used":31,"limit":100}}}]}
            """)
        try server.tell(#"{"type":"pair_cancel"}"#)
        try server.tell(#"{"type":"device_remove","id":"none"}"#)
        _ = await server.events.next("devices")
        await server.server.stop()
        for name in ["crossbar.db", "lock"] {
            let attributes = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600, name)
        }

        server = Running.make(folder)
        try await server.server.start(Running.hello(phone: true))
        let ready = await server.events.next("ready")
        XCTAssertEqual(ready["history_since"], json("1797033600"))
        await server.server.stop()

        server = try await Running.start(folder, phone: true)
        let limits = server.get("/api/v1/limits?timezone=UTC", Self.owner)
        XCTAssertEqual(Client.status(limits), 200)
        XCTAssertEqual(Client.body(limits), json(#"{"refreshing":false,"accounts":[]}"#))
        await server.server.stop()
    }

    func testAnotherMacWaitsForNewsAndGetsItAtOnce() async throws {
        var timing = Running.timing
        timing.newsWithin = .seconds(5)
        timing.longestBodyWait = .seconds(10)
        let folder = try temporaryFolder().appendingPathComponent("Server")
        let server = try await Running.start(folder, phone: false, macs: true, timing: timing)
        let (token, mini) = try await server.connectMac()
        _ = await server.events.next("devices")
        let macs = await server.events.next("macs")
        XCTAssertEqual(macs["macs"][0]["online"], json("false"))
        let usage = await server.events.next("usage")
        XCTAssertEqual(usage["days"], json("[]"))
        let sessions = await server.events.next("sessions")
        XCTAssertEqual(sessions["days"], json("[]"))

        // A month of costs is much larger than what a phone may send.
        let costs = (0..<13_000).map { "[\($0 * 600),1.234567]" }.joined(separator: ",")
        let report = """
        {"protocol":1,"now":1798340400,"name":"Mac mini","costs":{"claude":[\(costs)]},"accounts":[],
         "seats":{"apps":[{"app":"codex","presence":"inUse","current":[],"ready":["codex:a"],"effect":"immediate"}]}}
        """
        XCTAssertGreaterThan(report.utf8.count, 200_000)
        var answer = server.asMac("PUT /api/v1/mac/state", token, report)
        XCTAssertEqual(Client.status(answer), 200, answer)
        _ = await server.events.next("macs")
        let part = #"[1798340400,"claude","claude-opus-4-8","claude:a",1,2,3,4,5,0.25,1,14]"#
        let parts = Array(repeating: part, count: 4000).joined(separator: ",")
        answer = server.asMac("PUT /api/v1/mac/usage", token, #"{"days":[[20814,[\#(parts)]]],"all_days":[20814]}"#)
        XCTAssertEqual(Client.status(answer), 200, answer)
        let told = await server.events.next("usage")
        XCTAssertEqual((told["days"][0]["parts"] as? NSArray)?.count, 4000)
        answer = server.asMac("PUT /api/v1/mac/state", token, String(repeating: " ", count: 2 * 1024 * 1024 + 1))
        XCTAssertEqual(Client.status(answer), 413, answer)

        answer = server.asMac("GET /api/v1/mac/updates", token, "")
        let version = Client.body(answer)["version"].text
        let online = await server.events.next("macs")
        XCTAssertEqual(online["macs"][0]["online"], json("true"))
        let (port, line) = (server.port, "GET /api/v1/mac/updates?after=\(version)")
        let waiting = Task.detached { (Running.asMac(port, line, token, ""), ContinuousClock.now) }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(server.events.waiting, 0, "nothing is new")
        let start = ContinuousClock.now
        try server.tell(#"{"type":"change","id":"\#(Self.id)","mac":"\#(mini)","app":"codex","account_id":"codex:a"}"#)
        let (news, end) = await waiting.value
        XCTAssertEqual(Client.body(news)["requests"][0]["id"].text, Self.id)
        XCTAssertLessThan(end - start, .seconds(3))
        XCTAssertGreaterThan(end, start, "nothing was new before")
        var changes = await server.events.next("macs")
        XCTAssertEqual(changes["changes"][0]["state"].text, "waiting")
        answer = server.asMac("POST /api/v1/mac/requests/\(Self.id)", token, #"{"status":"started"}"#)
        XCTAssertEqual(Client.status(answer), 200)
        changes = await server.events.next("macs")
        XCTAssertEqual(changes["changes"][0]["state"].text, "running")
        await server.server.stop()
        XCTAssertFalse(server.log.text.contains(token), server.log.text)
    }

    func testStopEndsAWaitForNews() async throws {
        var timing = Running.timing
        timing.newsWithin = .seconds(30)
        let server = try await Running.start(try temporaryFolder(), phone: false, macs: true, timing: timing)
        let (token, _) = try await server.connectMac()
        let first = server.asMac("GET /api/v1/mac/updates", token, "")
        let line = "GET /api/v1/mac/updates?after=\(Client.body(first)["version"].text)"
        // One that leaves while it waits.
        let gone = try Client(server.port)
        gone.write("\(line) HTTP/1.1\r\nHost: \(server.host)\r\nAuthorization: Bearer \(token)\r\n\r\n")
        let port = server.port
        let waiting = Task.detached { Running.asMac(port, line, token, "") }
        try await Task.sleep(for: .milliseconds(300))
        gone.close()
        let start = ContinuousClock.now
        await server.server.stop()
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
        let answer = await waiting.value
        XCTAssertEqual(answer, "")
    }

    func testAWaitForNewsEndsInTime() async throws {
        var timing = Running.timing
        timing.newsWithin = .milliseconds(500)
        let server = try await Running.start(try temporaryFolder(), phone: false, macs: true, timing: timing)
        let (token, _) = try await server.connectMac()
        let first = server.asMac("GET /api/v1/mac/updates", token, "")
        let start = ContinuousClock.now
        let answer = server.asMac("GET /api/v1/mac/updates?after=\(Client.body(first)["version"].text)", token, "")
        XCTAssertEqual(Client.status(answer), 204, answer)
        XCTAssertGreaterThan(ContinuousClock.now - start, .milliseconds(400))
        XCTAssertTrue(answer.hasSuffix("\r\n\r\n"), answer)
        XCTAssertFalse(answer.contains("content-length"), answer)
        await server.server.stop()
    }

    private func assertFails(_ server: Running, _ failure: ServerFailure, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await server.server.start(Running.hello(phone: true))
            XCTFail("it started", file: file, line: line)
        } catch {
            XCTAssertEqual(error as ServerFailure, failure, file: file, line: line)
        }
    }
}

/// What a server said, as its one reader got it.
private final class Events: Sendable {
    private struct Line: @unchecked Sendable {
        /// A JSON object that nothing changes.
        let value: NSObject
    }

    private let lines = Mutex<(waiting: [Line], isFinished: Bool)>(([], false))

    init(_ stream: AsyncStream<LinkEvent>) {
        Task.detached { [self] in
            for await event in stream {
                let line = Line(value: json(event))
                lines.withLock { $0.waiting.append(line) }
            }
            lines.withLock { $0.isFinished = true }
        }
    }

    var waiting: Int { lines.withLock { $0.waiting.count } }

    /// The next message, which has to be of this type.
    func next(_ type: String, file: StaticString = #filePath, line: UInt = #line) async -> NSObject {
        for _ in 0..<1000 {
            if let first = lines.withLock({ $0.waiting.isEmpty ? nil : $0.waiting.removeFirst() }) {
                XCTAssertEqual(first.value["type"].text, type, "\(first.value)", file: file, line: line)
                return first.value
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("no \(type)", file: file, line: line)
        return NSNull()
    }

    /// Whether the stream ends, with nothing left in it but what was already there.
    func finished() async -> Bool {
        for _ in 0..<1000 {
            if lines.withLock({ $0.isFinished }) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }
}

private final class Log: Sendable {
    private let lines = Mutex<[String]>([])
    func add(_ line: String) { lines.withLock { $0.append(line) } }
    var text: String { lines.withLock { $0.joined(separator: "\n") } }
}

/// A socket as a phone or a program has it.
private final class Client: Sendable {
    private let descriptor: Mutex<Int32>

    init(_ port: Int) throws {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var on: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var time = timeval(tv_sec: 20, tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else {
            Darwin.close(socket)
            throw FileError()
        }
        descriptor = Mutex(socket)
    }

    deinit { close() }

    func close() {
        descriptor.withLock {
            if $0 >= 0 { Darwin.close($0) }
            $0 = -1
        }
    }

    /// As much as the server takes.
    func write(_ text: String) {
        let socket = descriptor.withLock { $0 }
        var rest = Array(text.utf8)[...]
        while !rest.isEmpty {
            let count = rest.withUnsafeBytes { Darwin.write(socket, $0.baseAddress, $0.count) }
            guard count > 0 else { return }
            rest = rest.dropFirst(count)
        }
    }

    func readSome() -> String {
        let socket = descriptor.withLock { $0 }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let count = read(socket, &buffer, buffer.count)
        return String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self)
    }

    /// Everything until the server closes.
    func readToEnd() -> String {
        var text = ""
        while true {
            let part = readSome()
            if part.isEmpty { return text }
            text += part
        }
    }

    static func status(_ answer: String) -> Int {
        let words = answer.split(separator: " ")
        return words.count > 1 ? Int(words[1]) ?? 0 : 0
    }

    static func body(_ answer: String) -> NSObject {
        json(answer.components(separatedBy: "\r\n\r\n").dropFirst().joined(separator: "\r\n\r\n"))
    }

    static func refusal(_ answer: String) -> String { "\(status(answer)) \(body(answer)["code"].text)" }
}

/// A server and the app's side of it.
private struct Running {
    let server: LocalServer
    let events: Events
    let log: Log
    var port = 0

    var host: String { "127.0.0.1:\(port)" }

    /// The Tailscale login of the Mac's user.
    static let owner = "me@example.com"

    static var timing: ServerTiming {
        var timing = ServerTiming()
        timing.headersWithin = .seconds(1)
        timing.longestBodyWait = .seconds(1)
        timing.discardWithin = .milliseconds(200)
        timing.lockPause = .milliseconds(20)
        return timing
    }

    static func hello(phone: Bool, macs: Bool = false) -> LinkHello {
        LinkHello(appVersion: "0.2.3", macID: UUID(uuidString: TestServer.mac)!, macName: "Test Mac", phone: phone, macs: macs)
    }

    static func make(_ folder: URL, usesPlaceholders: Bool = true, timing: ServerTiming = Running.timing) -> Running {
        let log = Log()
        let server = LocalServer(
            dataFolder: folder, page: nil, usesPlaceholders: usesPlaceholders, timing: timing, log: { log.add($0) })
        return Running(server: server, events: Events(server.events), log: log)
    }

    static func start(_ folder: URL, phone: Bool, macs: Bool = false, timing: ServerTiming = Running.timing) async throws -> Running {
        var running = make(folder, timing: timing)
        let greeting = hello(phone: phone, macs: macs)
        try await running.server.start(greeting)
        let ready = await running.events.next("ready")
        XCTAssertEqual(ready["protocol"], json("1"))
        XCTAssertEqual(ready["version"].text, greeting.appVersion)
        running.port = (ready["port"] as? Int) ?? 0
        XCTAssertEqual(running.port != 0, phone || macs)
        _ = await running.events.next("devices")
        if phone { try await running.signIn() }
        return running
    }

    /// Tells the server who the Mac's user is, and waits until it has taken that up.
    private func signIn() async throws {
        try tell(#"{"type":"publish","origin":null,"owner":"\#(Self.owner)"}"#)
        for _ in 0..<100 {
            if Client.status(get("/api/v1/apps", Self.owner)) == 200 { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("nobody is let in")
    }

    func tell(_ message: String) throws {
        guard let message = try LinkMessage.parse(Data(message.utf8)) else { return XCTFail("unknown: \(message)") }
        server.send(message)
    }

    /// Sends a request as written, with `$HOST` filled in, and returns the whole answer.
    static func send(_ port: Int, _ head: String, _ body: String = "") -> String {
        guard let client = try? Client(port) else { return "" }
        let head = head.replacingOccurrences(of: "$HOST", with: "127.0.0.1:\(port)")
        client.write("\(head)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
        return client.readToEnd()
    }

    static func asMac(_ port: Int, _ line: String, _ token: String, _ body: String) -> String {
        send(port, "\(line) HTTP/1.1\r\nHost: $HOST\r\nAuthorization: Bearer \(token)", body)
    }

    func send(_ head: String, _ body: String = "") -> String { Self.send(port, head, body) }
    func asMac(_ line: String, _ token: String, _ body: String) -> String { Self.asMac(port, line, token, body) }

    func get(_ path: String, _ login: String = "") -> String {
        send("GET \(path) HTTP/1.1\r\nHost: $HOST\(Self.from(login))")
    }

    func write(_ line: String, _ login: String, _ body: String) -> String {
        send("\(line) HTTP/1.1\r\nHost: $HOST\r\nOrigin: http://$HOST\(Self.from(login))", body)
    }

    private static func from(_ login: String) -> String { login.isEmpty ? "" : "\r\nTailscale-User-Login: \(login)" }

    /// Connects a second Mac and returns its token and id. The events after `pairing` are left.
    func connectMac() async throws -> (token: String, id: String) {
        try tell(#"{"type":"pair_start","mac":true}"#)
        let code = await events.next("pairing")
        let id = "9c2f6f0e-1111-4c55-8a7b-0d5c1c1f2a11"
        let pair = #"{"protocol":1,"code":"\#(code["code"].text)","mac":{"id":"\#(id)","name":"Mac mini"}}"#
        let answer = asMac("POST /api/v1/mac/pair", "", pair)
        XCTAssertEqual(Client.status(answer), 200, answer)
        let used = await events.next("pairing")
        XCTAssertEqual(used["ended"].text, "used")
        return (Client.body(answer)["token"].text, id)
    }
}
