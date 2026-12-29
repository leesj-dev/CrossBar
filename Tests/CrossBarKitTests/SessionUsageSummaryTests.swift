import CrossBarSessions
import CrossBarUsage
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

final class SessionUsageSummaryTests: XCTestCase {
    func test_textListsCostTokensAndLatestModel() throws {
        let usage = SessionUsage(
            requests: 3, tokens: TokenCounts(input: 1_000_000, output: 200_000),
            cost: 10, pricedRequests: 3, lastModel: "claude-opus-4-8")
        let summary = SessionUsageSummary(usage)
        XCTAssertEqual(summary.cost, 10)
        XCTAssertFalse(summary.isPartial)
        let parts = summary.text.components(separatedBy: " · ")
        XCTAssertEqual(parts.count, 3, summary.text)
        XCTAssertTrue(parts[0].hasPrefix("$"), summary.text)
        XCTAssertEqual(parts[1], "1.2M tokens")
        XCTAssertEqual(parts[2], ModelIdentity.displayName(ModelIdentity.id("claude-opus-4-8")))
    }

    func test_unpricedRequestsLeaveTheCostOutOrMarkItPartial() {
        let unknown = SessionUsage(requests: 1, tokens: TokenCounts(input: 10), lastModel: nil)
        let none = SessionUsageSummary(unknown)
        XCTAssertNil(none.cost)
        XCTAssertEqual(none.text, "10 tokens")

        let mixed = SessionUsage(
            requests: 2, tokens: TokenCounts(input: 20),
            cost: 1, pricedRequests: 1, lastModel: "not-a-model")
        XCTAssertTrue(SessionUsageSummary(mixed).isPartial)
    }

    func test_keyMatchesTheCollectorsSessionKeys() {
        let session = SessionSummary(tool: .codex, sessionID: "ABC", title: "t", projectPath: nil, lastActivity: Date(), isRunning: false)
        XCTAssertEqual(SessionUsageSummary.key(for: session), "codex:abc")
    }
    func test_childIDsReadsTheSubagentsTheParentRecorded() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent("antigravity/brain/PARENT/.system_generated/subagents", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in ["B-2.json", "a-1.json", "note.txt"] {
            try Data("{}".utf8).write(to: directory.appendingPathComponent(name))
        }
        XCTAssertEqual(AntigravitySubagents.childIDs(of: "PARENT", geminiHome: home), ["a-1", "b-2"])
        XCTAssertEqual(AntigravitySubagents.childIDs(of: "none", geminiHome: home), [])
    }

    func test_childIDsReadsWorkflowTaskLogsToo() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let parentID = "11111111-1111-1111-1111-111111111111"
        let subagentsDir = home.appendingPathComponent("antigravity/brain/\(parentID)/.system_generated/subagents", isDirectory: true)
        let tasksDir = home.appendingPathComponent("antigravity/brain/\(parentID)/.system_generated/tasks", isDirectory: true)
        try FileManager.default.createDirectory(at: subagentsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tasksDir, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: subagentsDir.appendingPathComponent("aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.json"))
        let logContent = """
        - [phase] Run batch
        - [agent:self] Chunk 01: done (BBBBBBBB-BBBB-BBBB-BBBB-BBBBBBBBBBBB): {"ok":true}
        - [agent:research] Chunk 02: done (cccccccc-cccc-cccc-cccc-cccccccccccc): {"ok":true}
        - ignored line (dddddddd-dddd-dddd-dddd-dddddddddddd)
        """
        try Data(logContent.utf8).write(to: tasksDir.appendingPathComponent("task-1.log"))
        XCTAssertEqual(
            AntigravitySubagents.childIDs(of: parentID, geminiHome: home),
            [
                "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
                "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb",
                "cccccccc-cccc-cccc-cccc-cccccccccccc"
            ]
        )
    }

    @MainActor
    func test_anAntigravityRowShowsUsageOnceItsChildrenAreRead() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let directory = home.appendingPathComponent("antigravity/brain/parent/.system_generated/subagents", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: directory.appendingPathComponent("child.json"))
        let history = UsageHistoryStore(collector: ParentAndChildCollector())
        await history.refresh()
        func session(_ tool: SessionTool, _ id: String) -> SessionSummary {
            SessionSummary(tool: tool, sessionID: id, title: "t", projectPath: nil, lastActivity: Date(), isRunning: false)
        }
        // Other tools have nothing to wait for.
        XCTAssertEqual(history.sessionUsage(for: session(.codex, "other"), geminiHome: home)?.tokens, 7)

        let parent = session(.antigravity, "parent")
        XCTAssertNil(history.sessionUsage(for: parent, geminiHome: home))
        while history.sessionUsage(for: parent, geminiHome: home) == nil { await Task.yield() }
        XCTAssertEqual(history.sessionUsage(for: parent, geminiHome: home)?.tokens, 30)

        // A new report has them read again, and the row keeps what it shows meanwhile.
        await history.refresh()
        XCTAssertEqual(history.sessionUsage(for: parent, geminiHome: home)?.tokens, 30)
    }

    func test_mergingAddsRequestsTokensAndCost() {
        let parent = SessionUsage(requests: 1, tokens: TokenCounts(input: 10), cost: 1, pricedRequests: 1, lastModel: "m")
        let child = SessionUsage(requests: 2, tokens: TokenCounts(input: 5), cost: 2, pricedRequests: 1, lastModel: "c")
        let sum = parent.merging(child)
        XCTAssertEqual(sum.requests, 3)
        XCTAssertEqual(sum.tokens.input, 15)
        XCTAssertEqual(sum.cost, 3)
        XCTAssertEqual(sum.pricedRequests, 2)
        XCTAssertEqual(sum.lastModel, "m")
    }
}

private struct ParentAndChildCollector: UsageCollecting {
    func collect(timeZone: TimeZone, parts: Bool) async throws -> UsageCollection {
        let sessions = ["antigravity:parent": 10, "antigravity:child": 20, "codex:other": 7]
            .mapValues { SessionUsage(requests: 1, tokens: TokenCounts(input: $0)) }
        return UsageCollection(report: UsageReport(
            rows: [], events: [], sessions: sessions, skipped: 0, timeZone: timeZone.identifier, updatedAt: Date()))
    }
}
