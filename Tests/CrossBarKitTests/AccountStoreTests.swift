import Security
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class AccountStoreTests: XCTestCase {
    func testUnreadableListIsKeptBeforeAddingAndNeverReplaced() async throws {
        let defaults = isolatedDefaults()
        let original = Data(#"{"accounts":[{"future":1}]}"#.utf8)
        let keys = ["codex@12345678": "saved"]
        defaults.set(keys, forKey: AccountKeyStore.storageKey)
        defaults.set(original, forKey: AccountStore.storageKey)
        let store = AccountStore.forTesting(defaults: defaults)
        XCTAssertEqual(defaults.data(forKey: "accounts.v1.unreadable"), original)
        XCTAssertTrue(store.isListUnreadable)
        XCTAssertTrue(AccountStore.forTesting(defaults: defaults).isListUnreadable, "the next launch says so too")
        XCTAssertEqual(defaults.dictionary(forKey: "crossbar.accountKeys.v1.unreadable") as? [String: String], keys)
        defaults.set([:], forKey: AccountKeyStore.storageKey)
        await store.added(kind: .codex, label: "New", credential: .oauth(.init(accessToken: "new")))
        XCTAssertEqual(AccountStore.load(from: defaults).accounts.map(\.label), ["New"])
        XCTAssertFalse(store.isListUnreadable)
        XCTAssertFalse(AccountStore.forTesting(defaults: defaults).isListUnreadable)
        let later = Data("{}".utf8)
        defaults.set(later, forKey: AccountStore.storageKey)
        let reopened = AccountStore.forTesting(defaults: defaults)
        _ = AccountStore.forTesting(defaults: defaults)
        await reopened.added(kind: .codex, label: "Next", credential: .oauth(.init(accessToken: "next")))
        XCTAssertEqual(defaults.data(forKey: "accounts.v1.unreadable.2"), later)
        XCTAssertNil(defaults.object(forKey: "accounts.v1.unreadable.3"))
        XCTAssertEqual(defaults.dictionary(forKey: "crossbar.accountKeys.v1.unreadable") as? [String: String], keys)
        XCTAssertEqual(defaults.data(forKey: "accounts.v1.unreadable"), original)
    }

    func testNonDataAccountListIsKept() async {
        let defaults = isolatedDefaults()
        defaults.set("future", forKey: AccountStore.storageKey)
        let store = AccountStore.forTesting(defaults: defaults)
        await store.added(kind: .codex, label: "New", credential: .oauth(.init(accessToken: "new")))
        XCTAssertEqual(defaults.string(forKey: "accounts.v1.unreadable"), "future")
    }

    func testFirstStoredCardWinsBeforeSortingAndDuplicatesStayRaw() throws {
        let defaults = isolatedDefaults()
        let first = Account(id: try XCTUnwrap(UUID(uuidString: "12345678-0000-4000-8000-000000000001")),
                            kind: .codex, label: "First", addedAt: .distantFuture)
        let other = Account(kind: .claude, label: "Other")
        let duplicate = Account(id: try XCTUnwrap(UUID(uuidString: "12345678-0000-4000-8000-000000000002")),
                                kind: .codex, label: "Duplicate", addedAt: .distantPast)
        var entries = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode([first, duplicate, other, first])) as? [[String: Any]])
        entries[1]["future"] = "keep"
        defaults.set(try JSONSerialization.data(withJSONObject: entries), forKey: AccountStore.storageKey)
        let store = AccountStore.forTesting(defaults: defaults)
        XCTAssertEqual(store.accounts.map(\.id), [other.id, first.id])
        store.rename(first.id, to: "Renamed")
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: AccountStore.storageKey))) as? [NSDictionary])
        XCTAssertEqual(Array(saved.suffix(2)), [entries[1] as NSDictionary, entries[3] as NSDictionary])
        XCTAssertEqual(AccountStore.load(from: defaults).accounts.map(\.label), ["Other", "Renamed"])
    }

    func testAnotherProvidersCopyOfAnAccountIsNotShownAndGoesWithIt() async throws {
        let defaults = isolatedDefaults()
        let first = Account(kind: .codex, label: "First")
        let copy = Account(id: first.id, kind: .claude, label: "Copy")
        defaults.set(try JSONEncoder().encode([first, copy]), forKey: AccountStore.storageKey)
        let store = AccountStore.forTesting(defaults: defaults)
        XCTAssertEqual(store.accounts.map(\.label), ["First"])
        try await store.remove(first.id)
        XCTAssertEqual(AccountStore.load(from: defaults).accounts, [])
    }

    func testAnAddedOrRenamedAccountAlwaysHasANameTheDashboardShows() async {
        let store = AccountStore.forTesting(defaults: isolatedDefaults())
        let blank = await store.added(kind: .claude, label: "  ", credential: .oauth(.init(accessToken: "first")))
        let bare = await store.added(kind: .codex, label: "chatgpt", credential: .oauth(.init(accessToken: "second")))

        XCTAssertEqual(store.accounts.map(\.label), ["Claude Account", "ChatGPT Account"])

        store.rename(blank.id, to: "Work")
        store.rename(bare.id, to: "")
        XCTAssertEqual(store.accounts.map(\.label), ["Work", "ChatGPT Account"])
        store.rename(blank.id, to: "Claude")
        XCTAssertEqual(store.accounts.map(\.label), ["Claude Account", "ChatGPT Account"])
        XCTAssertEqual(
            store.accounts.map { AccountCard(id: $0.cardID, kind: $0.kind, accountLabel: $0.label).labelBesideName },
            ["Claude Account", "ChatGPT Account"]
        )
    }

    func testAStoredAccountWithoutANameTheDashboardShowsIsNamedOnLoad() throws {
        let defaults = isolatedDefaults()
        let stored = [
            Account(kind: .codex, label: "", addedAt: Date(timeIntervalSince1970: 1)),
            Account(kind: .codex, label: "ChatGPT", addedAt: Date(timeIntervalSince1970: 2)),
            Account(kind: .claude, label: "Work", addedAt: Date(timeIntervalSince1970: 3))
        ]
        defaults.set(try JSONEncoder().encode(stored), forKey: AccountStore.storageKey)

        let store = AccountStore.forTesting(defaults: defaults)

        XCTAssertEqual(store.accounts.map(\.id), stored.map(\.id))
        XCTAssertEqual(store.accounts.map(\.label), ["ChatGPT Account", "ChatGPT Account", "Work"])
        let saved = try JSONDecoder().decode([Account].self, from: XCTUnwrap(defaults.data(forKey: AccountStore.storageKey)))
        XCTAssertEqual(saved.map(\.label), ["ChatGPT Account", "ChatGPT Account", "Work"], "the names are saved")
    }

    func testANewAccountNeverTakesTheCardIDOfOneAlreadyAdded() async throws {
        var ids = [
            "1A2B3C4D-0000-4000-8000-000000000001", "1A2B3C4D-0000-4000-8000-000000000002",
            "5E6F7A8B-0000-4000-8000-000000000003", "1A2B3C4D-0000-4000-8000-000000000004",
            "9C0D1E2F-0000-4000-8000-000000000005"
        ].compactMap(UUID.init(uuidString:))
        let store = AccountStore.forTesting(
            defaults: isolatedDefaults(), makeID: { ids.removeFirst() }
        )

        await store.added(kind: .claude, label: "Work", credential: .oauth(.init(accessToken: "work")))
        await store.added(kind: .claude, label: "Home", credential: .oauth(.init(accessToken: "home")))
        await store.added(kind: .claude, label: "Third", credential: .oauth(.init(accessToken: "third")))

        XCTAssertEqual(
            store.accounts.map(\.cardID), ["claude@1a2b3c4d", "claude@5e6f7a8b", "claude@9c0d1e2f"],
            "an id whose first 8 hex digits an added account of the kind already has is drawn again"
        )
    }

    func testAnEntryThisBuildCannotReadStaysStoredThroughAddRenameAndRemove() async throws {
        let defaults = isolatedDefaults()
        defaults.set(StoredAccountList.data, forKey: AccountStore.storageKey)
        let store = AccountStore.forTesting(defaults: defaults)
        let futureEntry = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(StoredAccountList.futureEntry.utf8)) as? NSDictionary)
        func storedList() throws -> NSArray {
            try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: AccountStore.storageKey))) as? NSArray)
        }

        XCTAssertEqual(store.accounts, [StoredAccountList.claude])
        let added = await store.added(kind: .codex, label: "Home", credential: .oauth(.init(accessToken: "key")))
        XCTAssertTrue(try storedList().contains(futureEntry), "kept through an add")
        store.rename(StoredAccountList.claude.id, to: "Renamed")
        XCTAssertTrue(try storedList().contains(futureEntry), "kept through a rename")
        try await store.remove(added.id)
        XCTAssertTrue(try storedList().contains(futureEntry), "kept through a remove")

        XCTAssertEqual(try storedList().count, 2, "the renamed account and the kept entry")
        XCTAssertEqual(AccountStore.forTesting(defaults: defaults).accounts.map(\.label), ["Renamed"])
    }

    // MARK: Changes that wait for the Keychain

    private func signIn(_ token: String, _ identity: String? = nil) -> AccountCredential {
        .oauth(.init(accessToken: token, extras: identity.map { [OAuthTokens.identityKey: $0] } ?? [:]))
    }

    func testTheKeychainIsNeverUsedOnTheMainThread() async throws {
        let vault = HeldVault()
        let store = AccountStore.forTesting(defaults: isolatedDefaults(), vault: vault)
        await store.added(kind: .claude, label: "First", credential: signIn("a", "a/org"))
        let account = await store.added(kind: .claude, label: "Second", credential: signIn("b", "b/org"))
        try await store.replaceCredential(signIn("c", "b/org"), for: account.id)
        _ = try await store.credential(for: account.id)
        try await store.remove(account.id)
        XCTAssertFalse(vault.wasUsedOnTheMainThread.value)
    }

    func testAnAccountBeingRemovedIsRemovedOnceAndGetsNoSignInBack() async throws {
        let vault = HeldVault()
        let store = AccountStore.forTesting(defaults: isolatedDefaults(), vault: vault)
        let account = await store.added(kind: .claude, label: "Work", credential: signIn("old"))
        vault.held.value = [.delete]
        let removal = Task { try await store.remove(account.id) }
        try await waitUntil { vault.waiting.value }

        XCTAssertEqual(store.removing, [account.id])
        XCTAssertEqual(store.accounts.map(\.id), [account.id], "it stays until its sign-in is gone")
        try await store.remove(account.id)
        let replacement = Task { try await store.replaceCredential(signIn("new"), for: account.id) }
        vault.release()
        try await removal.value
        try await replacement.value

        XCTAssertEqual(vault.deletes.value, 1)
        XCTAssertEqual(store.accounts, [])
        XCTAssertEqual(store.removing, [])
        XCTAssertNil(try vault.peek(account.id))
    }

    func testOneAccountAddedTwiceAtOnceIsAddedOnce() async throws {
        let vault = HeldVault()
        let store = AccountStore.forTesting(defaults: isolatedDefaults(), vault: vault)
        vault.held.value = [.save]
        let first = Task { try await store.add(kind: .claude, label: "One", credential: signIn("a", "acct/org")) }
        try await waitUntil { vault.waiting.value }
        let second = Task { try await store.add(kind: .claude, label: "Two", credential: signIn("b", "acct/org")) }
        await Task.yield()
        vault.release()
        _ = try await first.value
        do {
            _ = try await second.value
            XCTFail("The same account was added twice")
        } catch {
            XCTAssertEqual(error.localizedDescription, "This account is already added as One.")
        }
        XCTAssertEqual(store.accounts.map(\.label), ["One"])
    }

    func testTheListAgreesWithAKeychainThatRefusesOrAnswersAfterACancellation() async throws {
        let refusing = FailingVault()
        refusing.saveError.value = KeychainVaultError.status(errSecInteractionNotAllowed)
        let defaults = isolatedDefaults()
        let store = AccountStore.forTesting(defaults: defaults, vault: refusing)
        do {
            try await store.add(kind: .claude, label: "Work", credential: signIn("a"))
            XCTFail("The Keychain refused the sign-in")
        } catch {}
        XCTAssertEqual(store.accounts, [])
        XCTAssertNil(defaults.object(forKey: AccountStore.storageKey))

        let vault = HeldVault()
        let held = AccountStore.forTesting(defaults: isolatedDefaults(), vault: vault)
        vault.held.value = [.save]
        let add = Task { try await held.add(kind: .claude, label: "Work", credential: signIn("a")) }
        try await waitUntil { vault.waiting.value }
        add.cancel()
        vault.release()
        let account = try await add.value
        XCTAssertEqual(held.accounts, [account], "a sign-in that was saved is in the list")
        XCTAssertEqual(try vault.peek(account.id), signIn("a"))
    }
}
