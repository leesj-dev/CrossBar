import XCTest
@testable import CrossBarKit

/// Needs Attention, the account page's problem card, and the Usage tab warning wait for a refresh that fails.
@MainActor
final class LaunchAttentionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let claude = Provider(id: "claude@1", kind: .claude, accountLabel: "Personal")
    private let chatGPT = Provider(id: "codex@1", kind: .codex, accountLabel: "ChatGPT")

    private func weekly(_ provider: Provider) -> WidgetDescriptor {
        .percent(key: "weekly", provider: provider, title: "Weekly")
    }

    private func reading(_ provider: Provider, at date: Date) -> ProviderSnapshot {
        ProviderSnapshot(provider: provider, plan: nil, lines: [.percent("Weekly", 10)], refreshedAt: date)
    }

    /// A launch with Claude's reading from the last session, three hours old, and ChatGPT never read.
    private func launch(claude answers: [Result<ProviderSnapshot, RefreshFailure>]) -> WidgetDataStore {
        let defaults = isolatedDefaults()
        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots")
        cache.save([claude.id: reading(claude, at: now.addingTimeInterval(-3 * 3600))])
        let runtimes = [
            StubRuntime(provider: claude, descriptors: [weekly(claude)], results: answers),
            StubRuntime(provider: chatGPT, descriptors: [weekly(chatGPT)], snapshot: reading(chatGPT, at: now)),
        ]
        return WidgetDataStore.forTesting(runtimes, cache: cache, defaults: defaults, now: { self.now })
    }

    /// The accounts flagged on their account page and in the Usage tab's warning.
    private func flagged(_ store: WidgetDataStore) -> [String] {
        [claude, chatGPT].map(\.id).filter { store.problem(for: $0) != nil || store.notice(for: $0) != nil }
    }

    func testALaunchFlagsNoAccountBeforeARefreshFails() {
        let store = launch(claude: [.success(reading(claude, at: now))])
        XCTAssertEqual(flagged(store), [])
        XCTAssertEqual(store.stalenessHint(for: claude.id), "Last updated 3h ago", "the quiet clock still dates the old values")
    }

    func testAFailedRefreshIsFlaggedAtOnceBesideAPendingAccountAndClearsWhenItRecovers() async {
        let failure = RefreshFailure(message: "Sign in to Claude again.", kind: .refused)
        let store = launch(claude: [.failure(failure), .success(reading(claude, at: now))])

        await store.refresh(providerID: claude.id, force: true)
        XCTAssertEqual(flagged(store), [claude.id], "only the account that failed, not the one still loading")
        XCTAssertEqual(store.problem(for: claude.id), failure.message)

        await store.refresh(providerID: claude.id, force: true)
        XCTAssertEqual(flagged(store), [])
    }
}
