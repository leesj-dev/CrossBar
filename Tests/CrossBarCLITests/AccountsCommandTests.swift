import CrossBarSeats
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarCLI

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
final class AccountsCommandTests: XCTestCase {
    private let a = AccountKey(provider: "claude", identity: "acct-a/org-a")
    private let b = AccountKey(provider: "claude", identity: "acct-b/org-b")
    private let stranger = AccountKey(provider: "codex", identity: "id/s@example.com")
    private var accounts: [AccountEntry] {
        [
            AccountEntry(cardID: "claude@aaaa1111", provider: "claude", name: "Work", key: a),
            AccountEntry(cardID: "claude@bbbb2222", provider: "claude", name: "Home", key: b),
            AccountEntry(cardID: "claude@cccc3333", provider: "claude", name: "New", key: nil)
        ]
    }
    private var report: SeatsReport {
        SeatsReport(savedAt: Date(timeIntervalSince1970: 0), states: [
            SeatState(app: .claudeApp, presence: .inUse, current: [a], ready: [a, b], effect: .restartsApp),
            SeatState(app: .claudeCode, presence: .unused, effect: .immediate),
            SeatState(app: .codex, presence: .inUse, current: [stranger], ready: [stranger], effect: .immediate, problem: "Look here."),
            SeatState(app: .antigravity, presence: .notInstalled, effect: .immediate)
        ])
    }

    private func use(
        _ app: String, _ account: String, endsSessions: Bool = false, _ channel: FakeSeatsChannel
    ) async throws -> AccountsCommand.Output {
        try await AccountsCommand.use(
            app: app, account: account, endsSessions: endsSessions, accounts: accounts, clock: FakeClock(), channel: channel)
    }

    func testParsesItsArguments() throws {
        XCTAssertEqual(try CLICommand.parse(["accounts"]), .accounts(json: false))
        XCTAssertEqual(try CLICommand.parse(["accounts", "--json"]), .accounts(json: true))
        XCTAssertEqual(
            try CLICommand.parse(["accounts", "use", "claudeApp", "Claude@AAAA1111"]),
            .useAccount(app: "claudeApp", account: "claude@aaaa1111", endsSessions: false))
        XCTAssertEqual(
            try CLICommand.parse(["accounts", "use", "codex", "codex@a", "--yes"]),
            .useAccount(app: "codex", account: "codex@a", endsSessions: true))
        XCTAssertEqual(try CLICommand.parse(["accounts", "use", "--help"]), .help)
        for arguments in [
            ["accounts", "claude"], ["accounts", "--yes"], ["accounts", "use"], ["accounts", "use", "codex"],
            ["accounts", "use", "codex", "a", "b"], ["accounts", "use", "codex", "a", "--json"], ["accounts", "--force"]
        ] {
            XCTAssertThrowsError(try CLICommand.parse(arguments), "\(arguments)")
        }
    }

    func testJSONMapsCardsToKeysAndListsTheApps() async throws {
        let output = await AccountsCommand.list(
            json: true, accounts: accounts, macID: "5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10", lastReport: { nil }, clock: FakeClock(),
            channel: FakeSeatsChannel { _ in .finished(SeatsReply(report: self.report)) })
        XCTAssertEqual(output.code, 0)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.text.utf8)) as? [String: Any])
        XCTAssertEqual(root["schema"] as? String, "crossbar.accounts.v1")
        XCTAssertEqual(root["mac"] as? String, "5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10")
        XCTAssertEqual(root["savedAt"] as? String, "1970-01-01T00:00:00Z")
        let entries = try XCTUnwrap(root["accounts"] as? [String: [String: String]])
        XCTAssertEqual(entries["claude@aaaa1111"], ["provider": "claude", "name": "Work", "key": a.rawValue])
        XCTAssertEqual(entries["claude@cccc3333"], ["provider": "claude", "name": "New"])
        let apps = try XCTUnwrap(root["apps"] as? [[String: Any]])
        XCTAssertEqual(apps.map { $0["app"] as? String }, ["claudeApp", "claudeCode", "codex", "antigravity"])
        XCTAssertEqual(apps[0]["current"] as? [String], [a.rawValue])
        XCTAssertEqual(apps[0]["ready"] as? [String], [a.rawValue, b.rawValue].sorted())
        XCTAssertEqual(apps[0]["effect"] as? String, "restartsApp")
        XCTAssertEqual(apps[2]["problem"] as? String, "Look here.")
        XCTAssertNil(apps[0]["problem"])
    }

    func testTheMacIsTheOneTheAppNamedAndLeftOutBefore() async {
        let suite = "AccountsCommandTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(AccountDirectory.macID(defaults))
        defaults.set("5F0C0B52-3C1E-4A0E-9D57-0D5C1C1F2A10", forKey: "crossbar.macID.v1")
        XCTAssertEqual(AccountDirectory.macID(defaults), "5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10")
        let output = await AccountsCommand.list(
            json: true, accounts: [], macID: nil, lastReport: { nil }, clock: FakeClock(),
            channel: FakeSeatsChannel { _ in .finished(SeatsReply(report: self.report)) })
        XCTAssertFalse(output.text.contains("\"mac\""))
    }

    func testTextNamesAccountsAndTheClosedAppPrintsItsLastState() async {
        let channel = FakeSeatsChannel { _ in nil }
        channel.isAppRunning = false
        let output = await AccountsCommand.list(
            json: false, accounts: accounts, macID: nil, lastReport: { self.report }, clock: FakeClock(), channel: channel)
        XCTAssertEqual(output.code, 5)
        XCTAssertNotNil(output.message)
        XCTAssertEqual(output.text, """
        claudeApp: Work (claude@aaaa1111)
          can change to: Home (claude@bbbb2222)
        claudeCode: no account (not used)
        codex: Account \(stranger.shortName) (\(stranger.rawValue))
          Look here.

        claude@aaaa1111  \(a.rawValue)  Work
        claude@bbbb2222  \(b.rawValue)  Home
        claude@cccc3333  not read yet  New
        """)
    }

    func testUseTakesACardOrAKeyAndSaysWhatHappened() async throws {
        let channel = FakeSeatsChannel { _ in .finished(SeatsReply(report: self.report, outcome: .changed)) }
        let output = try await use("ClaudeApp", "claude@bbbb2222", endsSessions: true, channel)
        XCTAssertEqual(output.code, 0)
        XCTAssertEqual(output.text, "Claude Desktop now uses Home (claude@bbbb2222)")
        _ = try await use("codex", stranger.rawValue, channel)
        XCTAssertEqual(channel.sent, [.use(.claudeApp, b, endsSessions: true), .use(.codex, stranger, endsSessions: false)])
    }

    func testBadNamesNeverReachTheApp() async {
        let channel = FakeSeatsChannel { _ in XCTFail("must not ask"); return nil }
        for (app, account) in [("finder", "claude@aaaa1111"), ("codex", "claude@aaaa1111"), ("claudeApp", "claude@ffff0000")] {
            do {
                _ = try await use(app, account, channel)
                XCTFail("\(app) \(account)")
            } catch {
                guard case CLIError.usage = error else { return XCTFail("unexpected error \(error)") }
            }
        }
        let unread = try? await use("claudeApp", "claude@cccc3333", channel)
        XCTAssertEqual(unread?.code, 7)
        XCTAssertEqual(channel.sent, [])
    }

    func testExitCodesTellRefusedClosedAndUnfinishedApart() async throws {
        let refused = try await use("claudeCode", "claude@bbbb2222", FakeSeatsChannel { _ in
            .finished(SeatsReply(report: self.report, error: "Close the session first."))
        })
        XCTAssertEqual(refused.code, 7)
        XCTAssertEqual(refused.message, "Close the session first.")
        let silent = try await use("claudeCode", "claude@bbbb2222", FakeSeatsChannel { _ in nil })
        XCTAssertEqual(silent.code, 5)
        let slow = try await use("claudeCode", "claude@bbbb2222", FakeSeatsChannel { _ in .accepted })
        XCTAssertEqual(slow.code, 6)
    }
}
