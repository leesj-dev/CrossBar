import CrossBarSeats
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class SignInLinksTests: XCTestCase {
    private let a = AccountKey(provider: "claude", identity: "acct-a/org-a")
    private let b = AccountKey(provider: "claude", identity: "acct-b/org-b")

    func testLinksClaudeAndChatGPTAccountsToTheirPublishedKeys() async {
        let defaults = isolatedDefaults()
        let vault = InMemoryCredentialVault()
        let store = AccountStore.forTesting(defaults: defaults, vault: vault)
        let claude = await store.added(kind: .claude, label: "a@example.com", credential: .oauth(.init(accessToken: "k")))
        let codex = await store.added(kind: .codex, label: "b@example.com", credential: .oauth(.init(accessToken: "k")))
        let unread = await store.added(kind: .claude, label: "c@example.com", credential: .oauth(.init(accessToken: "k")))
        await store.added(kind: .zai, label: "Z", credential: .apiKey("key"))
        await AccountKeyStore(defaults: defaults).update(
            store.accounts, vault: vault,
            identities: [claude.cardID: "acct-a/org-a", codex.cardID: "acc-b/b@example.com"])

        let links = SignInLinks.read(defaults)

        let codexKey = AccountKey(provider: "codex", identity: "acc-b/b@example.com")
        XCTAssertEqual(links, [
            SignInLink(accountID: claude.cardID, kind: .claude, key: a),
            SignInLink(accountID: codex.cardID, kind: .codex, key: codexKey),
            SignInLink(accountID: unread.cardID, kind: .claude, key: nil)
        ])
        let entries = SignInLinks.entries(links, states: [
            SeatState(app: .claudeCode, presence: .inUse, current: [a], ready: [a], effect: .immediate),
            SeatState(app: .codex, presence: .inUse, ready: [codexKey], effect: .immediate)
        ])
        XCTAssertEqual(entries.map(\.active), [true, false, false])
        XCTAssertEqual(entries.map(\.switchable), [false, true, false])
    }

    func testClaudeCodeAndTheClaudeAppOnDifferentAccountsMarkBothAndOfferEachOther() {
        let links = [
            SignInLink(accountID: "claude@aaaa1111", kind: .claude, key: a),
            SignInLink(accountID: "claude@bbbb2222", kind: .claude, key: b),
            SignInLink(accountID: "claude@cccc3333", kind: .claude, key: AccountKey(provider: "claude", identity: "acct-c/org-c"))
        ]

        let entries = SignInLinks.entries(links, states: [
            SeatState(app: .claudeApp, presence: .inUse, current: [b], ready: [a, b], effect: .restartsApp),
            SeatState(app: .claudeCode, presence: .inUse, current: [a], ready: [a, b], effect: .immediate)
        ])

        XCTAssertEqual(entries.map(\.active), [true, true, false])
        XCTAssertEqual(entries.map(\.switchable), [true, true, false])
    }
}
