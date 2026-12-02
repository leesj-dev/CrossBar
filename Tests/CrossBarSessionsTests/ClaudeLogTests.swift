import XCTest
@testable import CrossBarSessions

final class ClaudeLogTests: XCTestCase {
    private var home: TestHome!
    private let a = ClaudeIdentity(account: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", org: "a0a0a0a0-a0a0-4a0a-8a0a-a0a0a0a0a0a0")
    private let b = ClaudeIdentity(account: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", org: "b0b0b0b0-b0b0-4b0b-8b0b-b0b0b0b0b0b0")

    override func setUp() { home = TestHome() }
    override func tearDown() { home.tearDown() }

    private func line(_ id: ClaudeIdentity) -> String {
        "2026-09-30 03:00:00 [info] [LocalSessionManager] Initialization succeeded — accountId=\(id.account), orgId=\(id.org), existingSessions=0"
    }

    private var log: URL { home.url.appendingPathComponent("main.log") }
    private let noise = String(repeating: String(repeating: "x", count: 99) + "\n", count: 6000) // ~600 KB

    func test_lastInitializationLineWins() {
        XCTAssertEqual(ClaudeLog.identity(in: [line(a), "noise", line(b)].joined(separator: "\n")), b)
    }

    func test_noInitializationLineGivesNil() {
        XCTAssertNil(ClaudeLog.identity(in: "nothing here"))
    }

    func test_otherManagersAreIgnored() {
        let other = "[LocalAgentModeSessionManager] Initialization succeeded — accountId=\(b.account), orgId=\(b.org)"
        XCTAssertNil(ClaudeLog.identity(in: other))
    }

    func test_findsLineFarAboveTheTail() throws {
        try (line(a) + "\n" + noise).write(to: log, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeLog.currentIdentity(log: log), a)
    }

    func test_prefersTailOverOlderLine() throws {
        try (line(a) + "\n" + noise + line(b) + "\n").write(to: log, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeLog.currentIdentity(log: log), b)
    }

    func test_missingLogGivesNil() {
        XCTAssertNil(ClaudeLog.currentIdentity(log: home.url.appendingPathComponent("missing.log")))
    }

    private var rotated: URL { home.url.appendingPathComponent("main1.log") }

    func test_fallsBackToRotatedLogWhenMainHasNoLine() throws {
        try (line(a) + "\n" + noise).write(to: rotated, atomically: true, encoding: .utf8)
        try "fresh start\n".write(to: log, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeLog.currentIdentity(log: log), a)
    }

    func test_lineInMainBeatsRotatedLog() throws {
        try (line(a) + "\n").write(to: rotated, atomically: true, encoding: .utf8)
        try (line(b) + "\n").write(to: log, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeLog.currentIdentity(log: log), b)
    }

    func test_changedFileIsReadAgain() throws {
        try (line(a) + "\n").write(to: rotated, atomically: true, encoding: .utf8)
        try "fresh start\n".write(to: log, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeLog.currentIdentity(log: log), a)
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line(b) + "\n").utf8))
        try handle.close()
        XCTAssertEqual(ClaudeLog.currentIdentity(log: log), b)
    }
}
