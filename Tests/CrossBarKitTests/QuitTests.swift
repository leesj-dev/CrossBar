import AppKit
import CrossBarSeats
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

/// Quitting while something is being saved. Nothing here quits: `terminateReply` only answers.
@MainActor
final class QuitTests: XCTestCase {
    private let old = OAuthTokens(accessToken: "old", refreshToken: "old-r", expiresAt: .distantPast)

    /// ChatGPT, whose renewals wait for `grant`.
    private nonisolated static func http(renewingAfter grant: HeldResponse) -> RoutingHTTPClient {
        RoutingHTTPClient { request in
            guard request.url == CodexLogin.tokenURL else { return .json(#"{"rate_limit":{"primary_window":{"used_percent":42}}}"#) }
            await grant.hold()
            return .json(#"{"access_token":"new","refresh_token":"new-r","expires_in":7200}"#)
        }
    }

    func testQuittingWaitsForARenewalAndItsSaveAndStartsNoOther() async throws {
        let grant = HeldResponse(), vault = HeldVault()
        let accounts = AccountStore.forTesting(defaults: isolatedDefaults(), vault: vault)
        let account = await accounts.added(kind: .codex, label: "Work", credential: .oauth(old))
        let other = await accounts.added(kind: .codex, label: "Other", credential: .oauth(old))
        let http = Self.http(renewingAfter: grant)
        let container = AppContainer.forTesting(accounts: accounts, defaults: isolatedDefaults(), http: http)
        let refresh = Task { await container.limitsStore.refresh(cardID: account.cardID, force: true) }
        await grant.waitUntilHeld()
        vault.held.value = [.update]
        var quits = 0

        let reply = AppDelegate.terminateReply(for: container.seats, saving: { container.stopRenewals(until: $0) }) { quits += 1 }
        XCTAssertEqual(reply, .terminateLater)
        _ = await container.limitsStore.refresh(cardID: other.cardID, force: true)
        XCTAssertEqual(http.requests.filter { $0.url == CodexLogin.tokenURL }.count, 1, "no renewal starts now")

        await grant.release()
        try await waitUntil { vault.waiting.value }
        XCTAssertEqual(quits, 0, "the renewed sign-in isn't saved yet")
        vault.release()
        try await waitUntil { quits == 1 }
        guard case .oauth(let saved)? = try vault.peek(account.id) else { return XCTFail("The sign-in is gone") }
        XCTAssertEqual(saved.refreshToken, "new-r")
        _ = await refresh.value

        XCTAssertNil(container.stopRenewals(until: .now + .seconds(10)), "nothing is left to save")
        container.resumeRenewals()
        let outcome = await container.limitsStore.refresh(cardID: other.cardID, force: true)
        XCTAssertEqual(outcome, .refreshed, "quitting was called off")
        XCTAssertEqual(http.requests.filter { $0.url == CodexLogin.tokenURL }.count, 2)
    }

    func testQuittingTriesAgainToSaveARenewalThatTheKeychainRefused() async throws {
        let grant = HeldResponse(), vault = HeldVault()
        await grant.release()
        let accounts = AccountStore.forTesting(defaults: isolatedDefaults(), vault: vault)
        let account = await accounts.added(kind: .codex, label: "Work", credential: .oauth(old))
        let container = AppContainer.forTesting(accounts: accounts, defaults: isolatedDefaults(), http: Self.http(renewingAfter: grant))
        vault.failingUpdates.value = 100
        _ = await container.limitsStore.refresh(cardID: account.cardID, force: true)
        vault.failingUpdates.value = 1

        await container.stopRenewals(until: .now + .seconds(10))?.value

        guard case .oauth(let saved)? = try vault.peek(account.id) else { return XCTFail("The sign-in is gone") }
        XCTAssertEqual(saved.refreshToken, "new-r")
    }

    /// An account can be added while quitting waits for a change of an app's account.
    func testQuittingWaitsForWhatIsSavedMeanwhile() async throws {
        let gate = HeldResponse(), save = HeldResponse()
        let a = AccountKey(provider: "claude", identity: "a"), b = AccountKey(provider: "claude", identity: "b")
        let seat = FakeSeat(.claudeApp, current: a, saved: [a, b], gate: gate)
        let lock = TemporaryHome().url.appendingPathComponent("SignIns/.lock")
        let store = SeatStore(
            controller: SeatController(adapters: [seat], browser: FakeBrowser(), lockFile: lock),
            keys: AccountKeyStore(defaults: isolatedDefaults()), defaults: isolatedDefaults())
        let change = Task { await store.change(.claudeApp, to: b, ending: .upTo(0)) }
        await gate.waitUntilHeld()
        var asked = 0, quits = 0
        let reply = AppDelegate.terminateReply(for: store, saving: { _ in
            asked += 1
            return asked == 2 ? Task { await save.hold() } : nil
        }) { quits += 1 }
        XCTAssertEqual(reply, .terminateLater)
        await gate.release()
        _ = await change.value
        try await waitUntil { asked == 2 }
        XCTAssertEqual(quits, 0)
        await save.release()
        try await waitUntil { quits == 1 }
    }

    /// The change of an app's account can start then, and another account can be added before it ends.
    func testQuittingAsksAgainAfterAChangeThatStartedMeanwhile() async throws {
        let gate = HeldResponse(), save = HeldResponse(), lastSave = HeldResponse()
        let a = AccountKey(provider: "claude", identity: "a"), b = AccountKey(provider: "claude", identity: "b")
        let seat = FakeSeat(.claudeApp, current: a, saved: [a, b], gate: gate)
        let lock = TemporaryHome().url.appendingPathComponent("SignIns/.lock")
        let store = SeatStore(
            controller: SeatController(adapters: [seat], browser: FakeBrowser(), lockFile: lock),
            keys: AccountKeyStore(defaults: isolatedDefaults()), defaults: isolatedDefaults())
        var unsaved = [save], quits = 0
        let reply = AppDelegate.terminateReply(for: store, saving: { _ in
            unsaved.isEmpty ? nil : { held in Task { await held.hold() } }(unsaved.removeFirst())
        }) { quits += 1 }
        XCTAssertEqual(reply, .terminateLater)
        let change = Task { await store.change(.claudeApp, to: b, ending: .upTo(0)) }
        await gate.waitUntilHeld()
        await save.release()
        try await Task.sleep(for: .milliseconds(100))
        unsaved = [lastSave]
        await gate.release()
        _ = await change.value
        try await waitUntil { unsaved.isEmpty }
        XCTAssertEqual(quits, 0)
        await lastSave.release()
        try await waitUntil { quits == 1 }
    }

    /// A sign-in replaced by another one needs no saving, even if the Keychain refused it.
    func testQuittingDoesNotWaitForASignInThatWasReplaced() async throws {
        let grant = HeldResponse(), vault = HeldVault()
        await grant.release()
        let accounts = AccountStore.forTesting(defaults: isolatedDefaults(), vault: vault)
        let account = await accounts.added(kind: .codex, label: "Work", credential: .oauth(old))
        let container = AppContainer.forTesting(accounts: accounts, defaults: isolatedDefaults(), http: Self.http(renewingAfter: grant))
        vault.failingUpdates.value = .max
        _ = await container.limitsStore.refresh(cardID: account.cardID, force: true)
        let saving = try XCTUnwrap(container.stopRenewals(until: .now + .seconds(60)))
        let signIn = try XCTUnwrap(container.limitsStore.runtime(for: account.cardID)?.signIn)
        let replacement = AccountRuntime(account: account, vault: vault, http: Self.http(renewingAfter: grant))
        container.limitsStore.replaceRuntime(replacement, snapshot: AccountSnapshot(cardID: account.cardID, displayName: "Work", lines: []))
        XCTAssertThrowsError(try signIn.requireAccount(), "nothing more is spent with it")

        let started = ContinuousClock.now
        await saving.value
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(10))
    }

    /// The time is given once, however often something new has to be saved.
    func testQuittingGivesAllSavesOneTime() async throws {
        let store = SeatStore(
            controller: SeatController(
                adapters: [], browser: FakeBrowser(), lockFile: TemporaryHome().url.appendingPathComponent("SignIns/.lock")),
            keys: AccountKeyStore(defaults: isolatedDefaults()), defaults: isolatedDefaults())
        var ends: Set<ContinuousClock.Instant> = []
        var asked = 0, quits = 0
        let reply = AppDelegate.terminateReply(for: store, timeout: .milliseconds(500), saving: { end in
            ends.insert(end)
            asked += 1
            return Task { try? await Task.sleep(for: .milliseconds(20)) }
        }) { quits += 1 }
        XCTAssertEqual(reply, .terminateLater)
        try await waitUntil { quits == 1 }
        XCTAssertGreaterThan(asked, 1)
        XCTAssertEqual(ends.count, 1)
    }

    func testQuittingDoesNotWaitForeverForARenewal() async throws {
        let grant = HeldResponse()
        let accounts = AccountStore.forTesting(defaults: isolatedDefaults())
        let account = await accounts.added(kind: .codex, label: "Work", credential: .oauth(old))
        let container = AppContainer.forTesting(accounts: accounts, defaults: isolatedDefaults(), http: Self.http(renewingAfter: grant))
        let refresh = Task { await container.limitsStore.refresh(cardID: account.cardID, force: true) }
        await grant.waitUntilHeld()
        let saving = try XCTUnwrap(container.stopRenewals(until: .now + .milliseconds(50)))
        await saving.value
        await grant.release()
        _ = await refresh.value
    }

    func testQuittingWaitsUntilTheAccountListFollowsTheKeychain() async throws {
        let vault = HeldVault()
        let accounts = AccountStore.forTesting(defaults: isolatedDefaults(), vault: vault)
        let container = AppContainer.forTesting(accounts: accounts, defaults: isolatedDefaults())
        XCTAssertNil(container.stopRenewals(until: .now + .seconds(10)))
        vault.held.value = [.save]
        let add = Task { try await accounts.add(kind: .codex, label: "Work", credential: .oauth(old)) }
        try await waitUntil { vault.waiting.value }
        let saving = try XCTUnwrap(container.stopRenewals(until: .now + .seconds(10)))
        vault.release()
        await saving.value
        XCTAssertEqual(accounts.accounts.map(\.label), ["Work"])
        _ = try await add.value
    }
}
