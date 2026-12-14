import CrossBarSwitch
import XCTest
@testable import CrossBarKit

@MainActor
final class SignInLinksTests: XCTestCase {
    private func cache(_ account: Account, identity: String?, in defaults: UserDefaults) {
        var snapshot = ProviderSnapshot(
            providerID: account.cardID, displayName: account.kind.displayName,
            lines: [.progress(label: "Weekly", used: 10, limit: 100, format: .percent)])
        snapshot.signInIdentity = identity
        let cache = ProviderSnapshotCache(userDefaults: defaults)
        cache.save(cache.load().merging([snapshot.providerID: snapshot]) { $1 })
    }

    func testLinksClaudeAndChatGPTAccountsToTheirLastReadingsIdentity() {
        let defaults = isolatedDefaults()
        let store = AccountStore(defaults: defaults, vault: InMemoryCredentialVault())
        let claude = store.add(kind: .claude, label: "a@example.com", credential: .oauth(.init(accessToken: "k")))
        let codex = store.add(kind: .codex, label: "b@example.com", credential: .oauth(.init(accessToken: "k")))
        let unread = store.add(kind: .claude, label: "c@example.com", credential: .oauth(.init(accessToken: "k")))
        store.add(kind: .zai, label: "Z", credential: .apiKey("key"))
        cache(claude, identity: "acct-a/org-a", in: defaults)
        cache(codex, identity: "acc-b/b@example.com", in: defaults)

        let links = SignInLinks.read(defaults)

        XCTAssertEqual(links, [
            SignInLink(accountID: claude.cardID, kind: .claude, identity: "acct-a/org-a"),
            SignInLink(accountID: codex.cardID, kind: .codex, identity: "acc-b/b@example.com"),
            SignInLink(accountID: unread.cardID, kind: .claude, identity: nil)
        ])
        let entries = SignInLinks.entries(links, statuses: [
            .claude: SignInStatus(current: "acct-a/org-a", saved: ["acct-a/org-a"]),
            .codex: SignInStatus(current: nil, saved: ["acc-b/b@example.com"])
        ])
        XCTAssertEqual(entries.map(\.active), [true, false, false])
        XCTAssertEqual(entries.map(\.switchable), [false, true, false])
    }

    func testClaudeCodeAndTheClaudeAppOnDifferentAccountsMarkBothAndOfferEachOther() {
        let links = [
            SignInLink(accountID: "claude@aaaa1111", kind: .claude, identity: "acct-a/org-a"),
            SignInLink(accountID: "claude@bbbb2222", kind: .claude, identity: "acct-b/org-b"),
            SignInLink(accountID: "claude@cccc3333", kind: .claude, identity: "acct-c/org-c")
        ]

        let entries = SignInLinks.entries(links, statuses: [
            .claude: SignInStatus(current: "acct-a/org-a", saved: ["acct-a/org-a", "acct-b/org-b"]),
            .claudeDesktop: SignInStatus(current: "acct-b/org-b", saved: ["acct-a/org-a", "acct-b/org-b"])
        ])

        XCTAssertEqual(entries.map(\.active), [true, true, false])
        XCTAssertEqual(entries.map(\.switchable), [true, true, false])
    }
}
