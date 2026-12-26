import CrossBarSeats
import XCTest
@testable import CrossBarCLI
@testable import CrossBarKit

/// Answers a request the way the test says the app does.
@MainActor
final class FakeSeatsChannel: SeatsChannel {
    var isAppRunning = true
    var respond: (SeatsRequest) -> SeatsSignal.Answer?
    private(set) var sent: [SeatsRequest] = []

    init(_ respond: @escaping (SeatsRequest) -> SeatsSignal.Answer?) { self.respond = respond }

    var answer: SeatsSignal.Answer? { sent.last.flatMap(respond) }
    func send(_ request: SeatsRequest, at time: Date) { sent.append(request) }
}

@MainActor
final class SwitchCommandTests: XCTestCase {
    private let a = AccountKey(provider: "claude", identity: "acct-a/org-a")
    private let b = AccountKey(provider: "claude", identity: "acct-b/org-b")
    private var links: [SignInLink] {
        [
            SignInLink(accountID: "claude@aaaa1111", kind: .claude, key: a),
            SignInLink(accountID: "claude@bbbb2222", kind: .claude, key: b),
            SignInLink(accountID: "claude@cccc3333", kind: .claude, key: AccountKey(provider: "claude", identity: "acct-c/org-c")),
            SignInLink(accountID: "codex@dddd4444", kind: .codex, key: nil)
        ]
    }

    private func report(code: AccountKey, problem: String? = nil) -> SeatsReport {
        SeatsReport(savedAt: Date(timeIntervalSince1970: 0), states: [
            SeatState(app: .claudeApp, presence: .inUse, effect: .restartsApp, problem: problem),
            SeatState(app: .claudeCode, presence: .inUse, current: [code], ready: [a, b], effect: .immediate),
            SeatState(app: .codex, presence: .inUse, effect: .immediate, problem: "Codex is signed in with an API key."),
            SeatState(app: .antigravity, presence: .inUse, effect: .immediate, problem: "not part of this output")
        ])
    }

    private func run(
        _ channel: FakeSeatsChannel, _ target: String? = nil, last: SeatsReport? = nil
    ) async -> SwitchCommand.Output {
        await SwitchCommand.run(target: target, links: links, lastReport: { last }, clock: FakeClock(), channel: channel)
    }

    private func json(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func entry(_ root: [String: Any], _ id: String) -> [String: Any]? {
        (root["accounts"] as? [String: Any])?[id] as? [String: Any]
    }

    func testParsesSwitchArguments() throws {
        XCTAssertEqual(try CLIArguments.parse(["switch"]), CLIArguments(switchSignIn: true))
        XCTAssertEqual(
            try CLIArguments.parse(["switch", "Claude@AAAA1111"]),
            CLIArguments(providerID: "claude@aaaa1111", switchSignIn: true))
        XCTAssertThrowsError(try CLIArguments.parse(["switch", "claude"]))
        XCTAssertThrowsError(try CLIArguments.parse(["switch", "claude@a", "codex@b"]))
    }

    func testListsActiveAndSwitchableAccounts() async throws {
        let channel = FakeSeatsChannel { _ in .finished(SeatsReply(report: self.report(code: self.a, problem: "Open Claude."))) }

        let output = await run(channel)

        XCTAssertEqual(channel.sent, [.state])
        XCTAssertEqual(output.code, 0)
        let root = try json(output.data)
        XCTAssertEqual(Set(root.keys), ["schema", "accounts", "problems"])
        XCTAssertEqual(root["schema"] as? String, "crossbar.switch.v1")
        XCTAssertEqual(entry(root, "claude@aaaa1111")?["active"] as? Bool, true)
        XCTAssertEqual(entry(root, "claude@aaaa1111")?["switchable"] as? Bool, false)
        XCTAssertEqual(entry(root, "claude@bbbb2222")?["switchable"] as? Bool, true)
        XCTAssertEqual(entry(root, "claude@cccc3333")?["switchable"] as? Bool, false, "nothing saved for C")
        XCTAssertEqual(entry(root, "codex@dddd4444")?["app"] as? String, "codex")
        XCTAssertEqual(root["problems"] as? [String: String], [
            "claudeDesktop": "Open Claude.", "codex": "Codex is signed in with an API key."
        ])
    }

    func testSwitchesThenPrintsTheNewState() async throws {
        let channel = FakeSeatsChannel { _ in .finished(SeatsReply(report: self.report(code: self.b), outcome: .changed)) }

        let output = await run(channel, "claude@bbbb2222")

        XCTAssertEqual(output.code, 0)
        XCTAssertEqual(channel.sent, [.useEverywhere(.claude, b)])
        let root = try json(output.data)
        XCTAssertEqual(entry(root, "claude@bbbb2222")?["active"] as? Bool, true)
        XCTAssertEqual(root["switched"] as? [String: String], ["account": "claude@bbbb2222", "outcome": "switched"])

        channel.respond = { _ in .finished(SeatsReply(report: self.report(code: self.b), outcome: .alreadyActive)) }
        let again = await run(channel, "claude@bbbb2222")
        XCTAssertEqual((try json(again.data)["switched"] as? [String: String])?["outcome"], "alreadyActive")
    }

    func testReportsAFailedSwitchAndStillPrints() async throws {
        let channel = FakeSeatsChannel { _ in
            .finished(SeatsReply(report: self.report(code: self.a), error: "Another account change is running on this Mac."))
        }
        let output = await run(channel, "claude@bbbb2222")

        XCTAssertEqual(output.code, 7)
        XCTAssertEqual(output.message, "Another account change is running on this Mac.")
        let root = try json(output.data)
        XCTAssertEqual(entry(root, "claude@aaaa1111")?["active"] as? Bool, true)
        XCTAssertNil(root["switched"])
    }

    func testRefusesUnknownAndUnreadAccounts() async throws {
        let channel = FakeSeatsChannel { _ in .finished(SeatsReply(report: self.report(code: self.a))) }

        let unknown = await run(channel, "claude@ffff0000")
        XCTAssertEqual(unknown.code, 2)
        XCTAssertTrue(unknown.data.isEmpty)
        XCTAssertEqual(channel.sent, [])

        let unread = await run(channel, "codex@dddd4444")
        XCTAssertEqual(unread.code, 7)
        XCTAssertNotNil(unread.message)
        XCTAssertEqual(entry(try json(unread.data), "claude@aaaa1111")?["active"] as? Bool, true)
        XCTAssertEqual(channel.sent, [.state], "it must not switch")
    }

    func testAClosedAppPrintsItsLastStateWithNothingSwitchable() async throws {
        let channel = FakeSeatsChannel { _ in nil }
        channel.isAppRunning = false

        let listed = await run(channel, last: report(code: a))
        XCTAssertEqual(listed.code, 0)
        XCTAssertNil(listed.message)
        let root = try json(listed.data)
        XCTAssertEqual(entry(root, "claude@aaaa1111")?["active"] as? Bool, true)
        XCTAssertEqual(links.compactMap { entry(root, $0.accountID)?["switchable"] as? Bool }, [false, false, false, false])

        let refused = await run(channel, "claude@bbbb2222", last: report(code: a))
        XCTAssertEqual(refused.code, 7)
        XCTAssertNotNil(refused.message)
        XCTAssertEqual(entry(try json(refused.data), "claude@aaaa1111")?["active"] as? Bool, true)
        XCTAssertEqual(channel.sent, [])

        let never = await run(channel)
        XCTAssertEqual(never.code, 0)
        XCTAssertEqual(entry(try json(never.data), "claude@aaaa1111")?["active"] as? Bool, false)
    }

    func testAnAppThatDoesNotAnswerCountsAsClosedAndOneThatTakesTooLongAsUnfinished() async throws {
        let clock = FakeClock()
        let start = clock.now()
        let silent = await SwitchCommand.run(
            target: "claude@bbbb2222", links: links, lastReport: { nil }, clock: clock, channel: FakeSeatsChannel { _ in nil })
        XCTAssertEqual(silent.code, 7)
        XCTAssertEqual(silent.message?.contains("not running"), true)
        XCTAssertLessThan(clock.now().timeIntervalSince(start), 7)

        let slowClock = FakeClock()
        let slow = await SwitchCommand.run(
            target: "claude@bbbb2222", links: links, lastReport: { nil }, clock: slowClock,
            channel: FakeSeatsChannel { _ in .accepted })
        XCTAssertEqual(slow.code, 7)
        XCTAssertEqual(slow.message?.contains("not finished"), true)
        XCTAssertLessThan(slowClock.now().timeIntervalSince(start), 120, "AgentsView stops the command after two minutes")
    }
}
