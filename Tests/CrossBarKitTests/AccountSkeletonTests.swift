import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class AccountSkeletonTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let chatGPT = AccountCard(id: "codex@1", kind: .codex, accountLabel: "ChatGPT")
    private let personal = AccountCard(id: "claude@1", kind: .claude, accountLabel: "Personal")
    private let work = AccountCard(id: "claude@2", kind: .claude, accountLabel: "Work")

    func testAnAccountIsASkeletonUntilItsFirstReadingAndAFailureIsNot() async {
        let session = MetricDescriptor.percent(key: "session", card: personal, title: "Session")
        let weekly = MetricDescriptor.percent(key: "weekly", card: personal, title: "Weekly")
        let codex = MetricDescriptor.percent(key: "weekly", card: chatGPT, title: "Weekly")
        let broken = MetricDescriptor.percent(key: "weekly", card: work, title: "Weekly")
        let failure = RefreshFailure(message: "Replace the token.", kind: .refused)
        let runtime = StubRuntime(card: work, descriptors: [broken], failure: failure)
        let store = LimitsStore.forTesting([runtime], defaults: isolatedDefaults(), now: { self.now })
        let groups = [
            CardMetrics(card: personal, metrics: [session, weekly]),
            CardMetrics(card: chatGPT, metrics: [codex]),
            CardMetrics(card: work, metrics: [broken])
        ]
        _ = await store.refresh(cardID: work.id, force: true)
        func skeletons() -> [[String]] { store.accounts(in: groups).map(\.waitingMetricIDs) }

        XCTAssertEqual(skeletons(), [[session.id, weekly.id], [], [codex.id]], "Work shares Claude's card, ahead of ChatGPT")

        store.snapshots[personal.id] = AccountSnapshot(card: personal, plan: nil, lines: [.percent("Weekly", 80)], refreshedAt: now)
        XCTAssertEqual(skeletons(), [[], [], [codex.id]])

        store.snapshots[chatGPT.id] = AccountSnapshot(card: chatGPT, plan: nil, lines: [.percent("Weekly", 10)], refreshedAt: now)
        XCTAssertEqual(skeletons(), [[], [], []])
    }
}
