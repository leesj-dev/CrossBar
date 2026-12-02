import CrossBarSessions
import CrossBarUsage
import XCTest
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
        let session = SessionSummary(id: "x", tool: .codex, sessionID: "ABC", title: "t", projectPath: nil, lastActivity: Date(), isRunning: false)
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
