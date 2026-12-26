import CrossBarSeats
import XCTest
@testable import CrossBarKit

@MainActor
final class AccountKeyStoreTests: XCTestCase {
    private func oauth(_ identity: String?) -> AccountCredential {
        .oauth(OAuthTokens(accessToken: "secret-token", extras: identity.map { [OAuthTokens.identityKey: $0] } ?? [:]))
    }

    func testEachProvidersIdentityMakesTheKey() async {
        let defaults = isolatedDefaults()
        let store = AccountStore(defaults: defaults, vault: InMemoryCredentialVault())
        let identities: [(ProviderKind, String)] = [
            (.claude, "acct/org"), (.codex, "id/Me@example.com"), (.copilot, "github:1"), (.cursor, "cursor:u"),
            (.amp, "amp:s"), (.devin, "devin:me@example.com/t"), (.grok, "me@example.com"), (.muse, "muse:me@example.com"),
            (.opencodeGo, "opencode:u:o")
        ]
        for (kind, identity) in identities { store.add(kind: kind, label: kind.rawValue, credential: oauth(identity)) }
        store.add(
            kind: .antigravity, label: "g",
            credential: .antigravity(AntigravityProfile(id: UUID(), email: "G@Example.com")))
        let keys = AccountKeyStore(defaults: defaults)

        await keys.update(store.accounts, vault: store.credentialVault, identities: [:])

        let expected = identities.map { AccountKey(provider: $0.0.rawValue, identity: $0.1) }
            + [AccountKey(provider: "antigravity", identity: "g@example.com")]
        XCTAssertEqual(store.accounts.map { keys.keys[$0.cardID] }, expected)
        XCTAssertEqual(AccountKeyStore.published(in: defaults), keys.keys)
        XCTAssertEqual(keys.cardIDs(for: expected[0]), [store.accounts[0].cardID])
    }

    func testThePublishedKeysHoldNoAddressAndNoCredential() async {
        let defaults = isolatedDefaults()
        let store = AccountStore(defaults: defaults, vault: InMemoryCredentialVault())
        store.add(kind: .codex, label: "Work", credential: oauth("id/me@example.com"))
        store.add(kind: .openrouter, label: "Key", credential: .apiKey("sk-secret"))
        await AccountKeyStore(defaults: defaults).update(store.accounts, vault: store.credentialVault, identities: [:])

        let text = "\(defaults.dictionary(forKey: AccountKeyStore.storageKey) ?? [:])"
        XCTAssertEqual(AccountKeyStore.published(in: defaults).count, 2)
        for word in ["@example.com", "secret", "id/me"] { XCTAssertFalse(text.contains(word), word) }
    }

    func testAnAPIKeyAccountKeepsItsKeyWhenTheAPIKeyIsReplaced() async throws {
        let defaults = isolatedDefaults()
        let store = AccountStore(defaults: defaults, vault: InMemoryCredentialVault())
        let account = store.add(kind: .openrouter, label: "Key", credential: .apiKey("one"))
        await AccountKeyStore(defaults: defaults).update(store.accounts, vault: store.credentialVault, identities: [:])
        let before = AccountKeyStore.published(in: defaults)[account.cardID]
        XCTAssertEqual(before?.isLocal, true)

        try store.replaceCredential(.apiKey("two"), for: account.id)
        // Another start of the app.
        let keys = AccountKeyStore(defaults: defaults)
        await keys.update(store.accounts, vault: store.credentialVault, identities: [:])

        XCTAssertEqual(keys.keys[account.cardID], before)
    }

    func testAnIdentityThatIsFoundLaterReplacesTheLocalKey() async throws {
        let defaults = isolatedDefaults()
        let store = AccountStore(defaults: defaults, vault: InMemoryCredentialVault())
        let claude = store.add(kind: .claude, label: "C", credential: oauth(nil))
        let grok = store.add(kind: .grok, label: "G", credential: oauth(nil))
        let keys = AccountKeyStore(defaults: defaults)
        await keys.update(store.accounts, vault: store.credentialVault, identities: [:])
        XCTAssertEqual(keys.keys.values.map(\.isLocal), [true, true])

        // Claude's comes with a reading, Grok's with a new sign-in.
        try store.replaceCredential(oauth("grok-user"), for: grok.id)
        keys.forget(grok.id)
        await keys.update(store.accounts, vault: store.credentialVault, identities: [claude.cardID: "acct/org"])

        XCTAssertEqual(keys.keys[claude.cardID], AccountKey(provider: "claude", identity: "acct/org"))
        XCTAssertEqual(keys.keys[grok.cardID], AccountKey(provider: "grok", identity: "grok-user"))
    }

    func testAKeychainThatCannotBeReadKeepsTheLastKeyAndIsAskedAgain() async {
        let defaults = isolatedDefaults()
        let vault = FailingVault()
        let store = AccountStore(defaults: defaults, vault: vault)
        let known = store.add(kind: .grok, label: "A", credential: oauth("grok-a"))
        await AccountKeyStore(defaults: defaults).update(store.accounts, vault: vault, identities: [:])
        let new = store.add(kind: .grok, label: "B", credential: oauth("grok-b"))

        vault.loadError.value = ProviderError.unavailable("locked")
        let keys = AccountKeyStore(defaults: defaults)
        await keys.update(store.accounts, vault: vault, identities: [:])
        XCTAssertEqual(keys.keys, [known.cardID: AccountKey(provider: "grok", identity: "grok-a")])

        vault.loadError.value = nil
        await keys.update(store.accounts, vault: vault, identities: [:])
        XCTAssertEqual(keys.keys[new.cardID], AccountKey(provider: "grok", identity: "grok-b"))
    }

    func testARemovedAccountsKeyGoes() async {
        let defaults = isolatedDefaults()
        let store = AccountStore(defaults: defaults, vault: InMemoryCredentialVault())
        let account = store.add(kind: .grok, label: "A", credential: oauth("grok-a"))
        let keys = AccountKeyStore(defaults: defaults)
        await keys.update(store.accounts, vault: store.credentialVault, identities: [:])
        store.remove(account.id)
        await keys.update(store.accounts, vault: store.credentialVault, identities: [:])
        XCTAssertTrue(AccountKeyStore.published(in: defaults).isEmpty)
    }

    func testTheContainerPublishesTheKeyOfAnAddedAccount() async throws {
        let defaults = isolatedDefaults()
        let store = AccountStore(defaults: defaults, vault: InMemoryCredentialVault())
        let container = AppContainer.forTesting(accounts: store, defaults: defaults) { accounts, _ in
            accounts.map { StubRuntime(
                provider: AccountProviderRuntime.provider(for: $0), descriptors: [],
                failure: RefreshFailure(message: "offline", kind: .offline)) }
        }
        let account = store.add(kind: .amp, label: "A", credential: oauth("amp:a"))
        for _ in 0..<200 where container.accountKeys.keys.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(AccountKeyStore.published(in: defaults)[account.cardID], AccountKey(provider: "amp", identity: "amp:a"))
    }
}
