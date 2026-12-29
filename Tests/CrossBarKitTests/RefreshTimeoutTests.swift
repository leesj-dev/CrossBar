import Foundation
import os
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class RefreshTimeoutTests: XCTestCase {
    func testHungProviderRefreshFailsAndStopsTheSpinner() async throws {
        let (card, descriptor) = makeProvider()
        let runtime = HangingProviderRuntime(card: card, descriptors: [descriptor])
        let store = makeStore(runtime: runtime, timeout: 0.05)

        let outcome = await store.refresh(cardID: card.id, force: true)

        XCTAssertEqual(outcome, .failed)
        try await waitUntil { runtime.wasCancelled }
        XCTAssertTrue(runtime.wasCancelled, "a refresh the store gave up on must be cancelled, or the hung work runs forever")
        XCTAssertTrue(store.refreshingCardIDs.isEmpty, "the spinner must stop when the deadline wins")
        XCTAssertEqual(store.errorMessage(for: card.id)?.hasPrefix("Refresh timed out after"), true)
        let next = await store.refresh(cardID: card.id)
        XCTAssertEqual(next, .backedOff)
    }

    func testRefreshInsideTheDeadlineStillSucceeds() async {
        let (card, descriptor) = makeProvider()
        let runtime = StubRuntime(
            card: card,
            descriptors: [descriptor],
            snapshot: AccountSnapshot(
                cardID: card.id,
                displayName: card.displayName,
                lines: [.progress(label: "Session", used: 42, limit: 100, format: .percent)]
            )
        )
        let store = makeStore(runtime: runtime, timeout: 0.05)

        let outcome = await store.refresh(cardID: card.id, force: true)

        XCTAssertEqual(outcome, .refreshed)
        XCTAssertNil(store.errorMessage(for: card.id))
        XCTAssertEqual(store.data(for: descriptor).used, 42)
    }

    func testAHungHourlyReadDoesNotHoldUpTheNextPassForAnotherAccount() async throws {
        let clock = TestClock(Date())
        let vault = StallingVault()
        let claude = try makeClaudeRuntime(vault, now: { clock.now })
        let (card, descriptor) = makeProvider()
        let other = StubRuntime(
            card: card,
            descriptors: [descriptor],
            snapshot: AccountSnapshot(cardID: card.id, displayName: card.displayName, lines: [], refreshedAt: clock.now)
        )
        let store = LimitsStore.forTesting([claude, other], defaults: isolatedDefaults(), now: { clock.now }, refreshTimeout: 0.05)
        await store.refreshAll()
        XCTAssertNotNil(store.snapshots[claude.card.id])
        XCTAssertEqual(other.refreshCount, 1)

        vault.stall()
        addTeardownBlock { vault.release() }
        Task {
            clock.set(clock.now.addingTimeInterval(RefreshSetting.interval / 2))
            await store.refreshHourlyReads()
            clock.set(clock.now.addingTimeInterval(RefreshSetting.interval / 2))
            await store.refreshAll()
        }

        try await waitUntil { other.refreshCount == 2 }
        XCTAssertEqual(other.refreshCount, 2, "a Claude hourly read stuck on its Keychain item must not hold up the next pass")
    }

    func testAPassJoinsAStuckKeychainReadInsteadOfStartingAnother() async throws {
        let vault = StallingVault()
        let runtime = try makeClaudeRuntime(vault)

        vault.stall()
        let passes = [Task { await runtime.refresh() }, Task { await runtime.refresh() }]
        try await waitUntil { vault.loads > 0 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(vault.loads, 1, "a stuck Keychain read holds a thread, so a second pass must wait on it, not start another")

        vault.release()
        for pass in passes {
            let snapshot = try await pass.value.get()
            XCTAssertFalse(snapshot.lines.isEmpty)
        }
    }

    func testAWriteDuringAStuckKeychainReadStillLeavesOneReadInFlight() async throws {
        let vault = StallingVault()
        let runtime = try makeClaudeRuntime(vault)

        vault.stall()
        let first = Task { await runtime.refresh() }
        try await waitUntil { vault.loads > 0 }
        try await runtime.signIn.replaceCredential(.oauth(OAuthTokens(accessToken: "renewed", refreshToken: "refresh")))
        let second = Task { await runtime.refresh() }
        let third = Task { await runtime.refresh() }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(vault.loads, 1, "a write must not let a second Keychain read start beside a stuck one")

        vault.release()
        for pass in [first, second, third] { _ = try await pass.value.get() }
        XCTAssertEqual(vault.loads, 2, "the passes after the write share one read made after it")
    }

    private func makeClaudeRuntime(_ vault: StallingVault, now: @escaping () -> Date = Date.init) throws -> AccountRuntime {
        let account = Account(kind: .claude, label: "Work")
        try vault.save(.oauth(OAuthTokens(accessToken: "token", refreshToken: "refresh")), for: account.id)
        let http = RoutingHTTPClient { _ in
            HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"five_hour":{"utilization":42,"resets_at":"2099-01-01T00:00:00.000Z"}}"#.utf8))
        }
        return AccountRuntime(account: account, vault: vault, http: http, now: now)
    }

    private func makeProvider() -> (AccountCard, MetricDescriptor) {
        let card = AccountCard(id: "test", kind: .codex)
        let descriptor = MetricDescriptor(
            card: card,
            key: "session",
            metricLabel: "Session",
            sample: MetricReading(title: "Session", kind: .percent, used: 0, limit: 100)
        )
        return (card, descriptor)
    }

    private func makeStore(runtime: any DescribedRuntime, timeout: TimeInterval) -> LimitsStore {
        let defaults = isolatedDefaults()
        return LimitsStore.forTesting([runtime], defaults: defaults, refreshTimeout: timeout)
    }
}

/// A vault whose reads block once stalled, the way a Keychain read waits on a prompt nobody answers.
final class StallingVault: CredentialVault, @unchecked Sendable {
    private let stored = InMemoryCredentialVault()
    private let stalled = OSAllocatedUnfairLock(initialState: false)
    private let loadCount = OSAllocatedUnfairLock(initialState: 0)
    private let gate = DispatchGroup()

    var loads: Int { loadCount.withLock { $0 } }

    func stall() {
        gate.enter()
        stalled.withLock { $0 = true }
    }

    func release() {
        stalled.withLock { $0 = false }
        gate.leave()
    }

    func load(_ id: UUID) throws -> AccountCredential? {
        loadCount.withLock { $0 += 1 }
        if stalled.withLock({ $0 }) { gate.wait() }
        return try stored.load(id)
    }

    func save(_ credential: AccountCredential, for id: UUID) throws { try stored.save(credential, for: id) }
    func update(_ credential: AccountCredential, for id: UUID) throws { try stored.update(credential, for: id) }
    func delete(_ id: UUID) throws { try stored.delete(id) }
}
