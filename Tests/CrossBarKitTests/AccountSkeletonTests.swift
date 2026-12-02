import XCTest
@testable import CrossBarKit

@MainActor
final class AccountSkeletonTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let chatGPT = Provider(id: "codex@1", kind: .codex, accountLabel: "ChatGPT")
    private let personal = Provider(id: "claude@1", kind: .claude, accountLabel: "Personal")
    private let work = Provider(id: "claude@2", kind: .claude, accountLabel: "Work")

    func testAnAccountIsASkeletonUntilItsFirstReadingAndAFailureIsNot() async {
        let session = WidgetDescriptor.percent(key: "session", provider: personal, title: "Session")
        let weekly = WidgetDescriptor.percent(key: "weekly", provider: personal, title: "Weekly")
        let codex = WidgetDescriptor.percent(key: "weekly", provider: chatGPT, title: "Weekly")
        let broken = WidgetDescriptor.percent(key: "weekly", provider: work, title: "Weekly")
        let failure = RefreshFailure(message: "Replace the token.", kind: .refused)
        let runtime = StubRuntime(provider: work, descriptors: [broken], failure: failure)
        let store = WidgetDataStore.forTesting([runtime], defaults: isolatedDefaults(), now: { self.now })
        let groups = [
            ProviderMetrics(provider: personal, metrics: [session, weekly]),
            ProviderMetrics(provider: chatGPT, metrics: [codex]),
            ProviderMetrics(provider: work, metrics: [broken]),
        ]
        _ = await store.refresh(providerID: work.id, force: true)
        func skeletons() -> [[String]] { store.accounts(in: groups).map(\.waitingMetricIDs) }

        XCTAssertEqual(skeletons(), [[session.id, weekly.id], [], [codex.id]], "Work shares Claude's card, ahead of ChatGPT")

        store.snapshots[personal.id] = ProviderSnapshot(provider: personal, plan: nil, lines: [.percent("Weekly", 80)], refreshedAt: now)
        XCTAssertEqual(skeletons(), [[], [], [codex.id]])

        store.snapshots[chatGPT.id] = ProviderSnapshot(provider: chatGPT, plan: nil, lines: [.percent("Weekly", 10)], refreshedAt: now)
        XCTAssertEqual(skeletons(), [[], [], []])
    }
}
