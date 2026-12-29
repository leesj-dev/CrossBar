import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class DisabledAccountTests: XCTestCase {
    func testThePauseIsSavedAndAnOlderListReadsAsEnabled() async throws {
        let defaults = isolatedDefaults()
        let store = AccountStore.forTesting(defaults: defaults)
        let account = await store.added(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "k")))
        XCTAssertTrue(account.isEnabled)

        store.setEnabled(false, for: account.id)
        XCTAssertEqual(AccountStore.load(from: defaults).accounts.map(\.isEnabled), [false])

        store.setEnabled(true, for: account.id)
        XCTAssertEqual(AccountStore.load(from: defaults).accounts.map(\.isEnabled), [true])
    }

    func testAPausedAccountIsNotPrintedOrAskedToRefresh() async throws {
        let defaults = isolatedDefaults()
        let store = AccountStore.forTesting(defaults: defaults)
        let account = await store.added(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "k")))
        AccountSnapshotCache(userDefaults: defaults).save([account.cardID: AccountSnapshot(
            cardID: account.cardID, displayName: "Codex", lines: [.progress(label: "Weekly", used: 1, limit: 100, format: .percent)])])

        store.setEnabled(false, for: account.id)

        XCTAssertEqual(try UsageReader.accountIDs(in: defaults), [])
        XCTAssertEqual(try UsageReader.accountIDs(in: defaults, token: "codex"), [], "it exists, so the name is known")
        XCTAssertFalse(try UsageReader.read(defaults).hasSnapshots)
    }

    func testAPausedAccountIsNotRead() async throws {
        var account = Account(kind: .codex, label: "Work")
        account.isPaused = true
        let vault = InMemoryCredentialVault()
        try vault.save(.oauth(.init(accessToken: "key")), for: account.id)
        let http = RoutingHTTPClient { _ in HTTPResponse(statusCode: 401, headers: [:], body: Data()) }
        let runtime = AccountRuntime(account: account, vault: vault, http: http)
        let store = LimitsStore.forTesting([runtime], defaults: isolatedDefaults())

        let forced = await store.refresh(cardID: account.cardID, force: true)
        await store.refreshAll(force: true)

        XCTAssertEqual(forced, .skipped)
        XCTAssertTrue(http.requests.isEmpty)
    }

    /// A refresh that waits for the one that runs must not follow it, and the provider's wish to wait is kept.
    func testPausingDuringAReadEndsItAndStartsNoOther() async throws {
        var account = Account(kind: .codex, label: "Work")
        let vault = InMemoryCredentialVault()
        try vault.save(.oauth(.init(accessToken: "key")), for: account.id)
        let gate = HeldResponse()
        let http = RoutingHTTPClient { _ in
            await gate.hold()
            return HTTPResponse(statusCode: 429, headers: ["Retry-After": "3600"], body: Data())
        }
        let runtime = AccountRuntime(account: account, vault: vault, http: http)
        let store = LimitsStore.forTesting([runtime], defaults: isolatedDefaults())
        let id = account.cardID

        async let first = store.refresh(cardID: id, force: true)
        await gate.waitUntilHeld()
        async let second = store.refresh(cardID: id, force: true)
        try await Task.sleep(for: .milliseconds(50))
        account.isPaused = true
        _ = store.apply([account], registry: CardRegistry(accounts: [account])) { _ in runtime }
        await gate.release()

        let outcomes = await [first, second]
        XCTAssertFalse(outcomes.contains(.refreshed))
        XCTAssertEqual(http.requests.count, 1)
        XCTAssertNotNil(store.backoffs[id])
    }

    func testAPausedAccountLeavesTheDashboardAndGivesUpItsBadge() {
        var paused = Account(kind: .codex, label: "Home")
        paused.isPaused = true
        let registry = CardRegistry(accounts: [Account(kind: .codex, label: "Work"), paused])
        let layout = LayoutStore(registry: registry, defaults: isolatedDefaults())

        XCTAssertEqual(layout.enabledCards().map(\.accountLabel), ["Work"])
        XCTAssertEqual(layout.displayGroups.map(\.card.accountLabel), ["Work"])
        XCTAssertEqual(layout.orderedCards().count, 2, "the Accounts list keeps it")
        XCTAssertNil(layout.enabledCards().first?.badge, "one account of a kind needs no letter")
    }
}
