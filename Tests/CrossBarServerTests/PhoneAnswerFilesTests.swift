import CrossBarMessages
import CrossBarUsage
import Foundation
import XCTest
@testable import CrossBarServer

private let mini = "9c2f6f0e-1111-4c55-8a7b-0d5c1c1f2a11"
private let work = "claude:0123456789abcdef"
private let personal = "claude:fedcba9876543210"
private let team = "codex:99aabbccddeeff00"

/// What a phone gets, as the files that the page's tests read too, so that neither side can change alone.
final class PhoneAnswerFilesTests: XCTestCase {
    /// This Mac with its accounts and apps, five days of readings, and a Mac mini that is off.
    private func server() throws -> TestServer {
        let server = try TestServer(empty: true)
        let database = server.state.database
        func store(_ resource: String, _ window: Int, _ at: Int, _ used: Double, resets: Int) throws {
            let sample = Sample(fetchedAt: at, used: used, limit: 100, resetsAt: resets, windowSeconds: window, plan: "Max")
            try database.store(account: work, resource: resource, mac: TestServer.mac, sample, onConflict: .keep)
        }
        // Three days before the promotion, which say what is usual, and two in the chart.
        var costs: [String] = []
        for (day, dollars) in [(17, 8), (18, 10), (19, 6), (25, 7), (26, 16)] {
            func time(_ clock: String) -> Int { t("2026-12-\(day)T\(clock)Z") }
            for (clock, used) in [("09:50", 0.0), ("10:10", 8), ("10:35", 20), ("11:00", 20)] {
                try store("session", 18_000, time(clock), used, resets: time("14:50"))
            }
            costs += ["[\(time("10:20")),\(dollars)]", "[\(time("10:50")),0.0001]"]
        }
        for (at, used, resets) in [("12-14T03", 12.5, "12-16"), ("12-17T03", 8, "12-23"), ("12-22T16", 64, "12-23"), ("12-26T04", 25, "12-30")] {
            try store("weekly", 604_800, t("2026-\(at):00Z"), used, resets: t("2026-\(resets)T00:00Z"))
        }
        server.tell(TestServer.limits)
        server.tell(TestServer.seats)
        server.tell(#"{"type":"costs","costs":{"claude":[\#(costs.joined(separator: ","))]}}"#)

        try database.add(
            Device(id: Secret.uuid(), name: "Mac mini", mac: mini, createdAt: TestServer.now - 86_400, lastSeenAt: TestServer.now - 10_800),
            tokenHash: Secret.hash("mini"))
        try server.state.knowMacs()
        let report = """
        {"protocol":1,"now":\(TestServer.now),"name":"Mac mini","is_all":true,
         "accounts":[{"key":"\(team)","provider":"codex","provider_name":"ChatGPT","name":"Team","plan":"Business","fetched_at":\(TestServer.now - 10_800),
           "expires_at":\(TestServer.now - 10_200),"resources":{"credits":{"kind":"balance","unit":"credits","available":821}},"titles":{"credits":"Extra Usage"}}],
         "seats":{"apps":[{"app":"codex","presence":"inUse","current":["\(team)"],"ready":["\(team)"],"effect":"restartsApp"},
           {"app":"claudeCode","presence":"unused","current":[],"ready":[],"effect":"immediate"}]}}
        """
        let got = server.send("PUT", "/api/v1/mac/state", [("host", TestServer.local), ("authorization", "Bearer mini")], report)
        XCTAssertEqual(got.status, 200)
        return server
    }

    /// Ignore platform differences beyond six decimal places in burn rates.
    private static func rounded(_ value: NSObject) -> NSObject {
        switch value {
        case let object as [String: NSObject]: object.mapValues(rounded) as NSDictionary
        case let list as [NSObject]: list.map(rounded) as NSArray
        case let number as Double: ((number * 1e6).rounded() / 1e6) as NSNumber
        default: value
        }
    }

    private func assertAnswer(_ got: TestServer.Got, _ name: String, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(got.status, 200, file: file, line: line)
        try Fixture.assertSame(got.body, "web/\(name).json", file: file, line: line)
    }

    func testWhatThePageShows() throws {
        let server = try server()
        try assertAnswer(server.enter(server.code(canChange: true)), "pair")
        let cookie = server.pair(canChange: true)
        func get(_ path: String) -> TestServer.Got { server.get("/api/v1/\(path)", cookie) }
        try assertAnswer(get("limits?\(TestServer.seoul)"), "limits")
        try assertAnswer(get("limits/history?account_id=\(work)&resource=weekly&\(TestServer.seoul)"), "history")
        let rate = get("limits/burn-rate?\(TestServer.seoul)")
        XCTAssertEqual(rate.status, 200)
        try Fixture.assertSame(Self.rounded(rate.body), "web/burn-rate.json")
        try assertAnswer(get("apps"), "apps")
    }

    /// With one Claude account, whose usage can be told, and what two Macs used in the last days.
    func testWhatTokensThePageShows() throws {
        let server = try TestServer(empty: true)
        let database = server.state.database
        try database.add(
            Device(id: Secret.uuid(), name: "Mac mini", mac: mini, createdAt: TestServer.now, lastSeenAt: TestServer.now),
            tokenHash: Secret.hash("mini"))
        try server.state.knowMacs()
        func part(_ at: String, _ harness: Harness, _ model: String, _ tokens: TokenCounts, _ cost: Double) -> UsagePart {
            var part = UsagePart(start: t("2026-12-\(at)Z"), harness: harness, model: model, session: "\(harness.rawValue):\(at.prefix(2))")
            part.amount.requests = 1
            part.amount.tokens = tokens
            part.amount.cost = cost
            part.amount.pricedRequests = 1
            part.amount.pricedTokens = tokens.total
            return part
        }
        func use(_ mac: String, _ parts: [UsagePart]) throws {
            for (day, parts) in Dictionary(grouping: parts, by: { Clock.utcDay($0.start) }) {
                try database.write(.usage, mac: mac, day: day, parts: String(decoding: try JSON.encoder.encode(parts), as: UTF8.self))
            }
        }
        let long = TokenCounts(input: 20_000, output: 80_000, cacheRead: 8_400_000, cacheWrite: 500_000)
        let short = TokenCounts(input: 10_000, output: 20_000, cacheRead: 1_170_000)
        // The Mac mini has a copy of this session.
        let copied = part("26T08:45", .claude, "claude-opus-5-5", long, 7.5)
        try use(TestServer.mac, [
            part("23T02:00", .claude, "claude-opus-5-5", long, 7.5), part("23T05:15", .claude, "claude-sonnet-5-5", short, 0.75),
            part("25T01:30", .claude, "claude-opus-5-5", short, 1.25), part("25T06:00", .codex, "gpt-6-sol", long, 4.5),
            copied, part("27T02:15", .claude, "claude-opus-5-5", short, 1.25)
        ])
        try use(mini, [copied, part("26T12:00", .codex, "gpt-6-sol", short, 0.5)])
        for (at, used, resets) in [("23T03:00", 12.0, "24"), ("25T02:00", 4, "31"), ("26T04:00", 5, "31"), ("26T10:00", 11, "31"), ("27T03:00", 13, "31")] {
            let sample = Sample(
                fetchedAt: t("2026-12-\(at)Z"), used: used, limit: 100, resetsAt: t("2026-12-\(resets)T00:00Z"), windowSeconds: 604_800, plan: "Max")
            try database.store(account: work, resource: "weekly", mac: TestServer.mac, sample, onConflict: .keep)
        }
        let cookie = server.pair(canChange: false)
        try assertAnswer(server.get("/api/v1/usage?\(TestServer.seoul)&period=7d", cookie), "usage")
        let history = server.get("/api/v1/limits/history?account_id=\(work)&resource=weekly&\(TestServer.seoul)&usage=true", cookie)
        XCTAssertEqual(history.body["usage"].text, "included")
        try assertAnswer(history, "history-usage")
    }

    func testHowAChangeGoes() throws {
        let server = try server()
        let cookie = server.pair(canChange: true)
        var changes: [String: NSObject] = [:]
        func note(_ expected: String, _ got: TestServer.Got) {
            XCTAssertEqual(got.body["state"].text, expected)
            changes[expected] = got.body
        }
        func change(_ digit: Int, _ said: [String]) -> TestServer.Got {
            let id = String(TestServer.id.dropLast()) + "\(digit)"
            let asked = server.wish(id, cookie, "claudeApp", personal)
            XCTAssertEqual(asked.status, 202)
            for message in said { server.tell(message.replacingOccurrences(of: "$ID", with: id)) }
            return said.isEmpty ? asked : server.get("/api/v1/changes/\(id)", cookie)
        }
        let started = #"{"type":"started","id":"$ID"}"#
        func result(_ rest: String) -> [String] { [started, #"{"type":"result","id":"$ID",\#(rest)}"#] }

        note("done", change(1, result(#""status":"done""#)))
        note("failed", change(2, result(#""status":"failed","message":"Claude is open in another window. Close it, then try again.""#)))
        note("needs_confirmation", change(3, result("""
        "status":"needs_confirmation","sessions":2,"title":"Change Claude Desktop to Personal?",
        "message":"Claude Desktop will quit and reopen. 2 Code sessions in it will stop.","confirm":"Quit and Reopen"
        """)))
        note("waiting", change(4, []))
        server.now += 60
        note("expired", server.get("/api/v1/changes/\(TestServer.id.dropLast())4", cookie))
        note("running", change(5, [started]))
        server.now += 200
        note("unknown", server.get("/api/v1/changes/\(TestServer.id.dropLast())5", cookie))
        try Fixture.assertSame(changes as NSDictionary, "web/changes.json")
    }

    /// By code, each as the answer to a request that a phone can send.
    func testWhyAPhoneGetsNothing() throws {
        let server = try server()
        let viewer = server.pair(canChange: false)
        let cookie = server.pair(canChange: true)
        var refusals: [String: NSObject] = [:]
        func note(_ got: TestServer.Got, line: UInt = #line) {
            XCTAssertGreaterThanOrEqual(got.status, 400, line: line)
            let code = got.body["code"].text
            XCTAssertNil(refusals[code], "\(code) again", line: line)
            refusals[code] = ["status": got.status, "body": got.body] as NSDictionary
        }
        func wish(_ digit: Int, _ app: String, _ account: String, on mac: String = TestServer.mac) -> TestServer.Got {
            let body = #"{"mac":"\#(mac)","app":"\#(app)","account_id":"\#(account)"}"#
            return server.write("PUT", "/api/v1/changes/\(TestServer.id.dropLast())\(digit)", cookie, body)
        }
        note(server.get("/api/v1/limits?\(TestServer.seoul)", ""))
        note(server.get("/api/v1/limits", cookie))
        note(server.get("/api/v1/weather", cookie))
        note(server.wish(TestServer.id, viewer, "claudeApp", personal))
        note(wish(1, "claudeCode", personal))
        note(wish(1, "claudeApp", "claude:z", on: "nobody"))
        note(wish(1, "codex", team, on: mini))
        XCTAssertEqual(wish(1, "claudeApp", personal).status, 202)
        note(wish(1, "claudeApp", work))
        note(wish(2, "claudeApp", work))
        let starting = try TestServer(empty: true)
        note(starting.wish(TestServer.id, starting.pair(canChange: true), "codex", "codex:a"))
        let code = server.code(canChange: false)
        note(server.enter(code == "0000-0000" ? "1111-1111" : "0000-0000"))
        XCTAssertEqual(server.enter(code).status, 200)
        note(server.enter(code))
        try server.state.database.connection.script("DROP TABLE sample")
        note(server.get("/api/v1/limits?\(TestServer.seoul)", cookie))
        try Fixture.assertSame(refusals as NSDictionary, "web/refusals.json")
    }
}
