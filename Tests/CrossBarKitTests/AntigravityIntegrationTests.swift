import CrossBarUsage
import Foundation
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class AntigravityIntegrationTests: XCTestCase {
    private nonisolated static let usage = Data("""
    {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[
      {"id":"gemini-5h","window":"5h","remaining_fraction":0.75}
    ]}]}}}
    """.utf8)

    private func container(
        _ accounts: AccountStore, _ defaults: UserDefaults, history: UsageHistoryStore? = nil,
        usage: @escaping @Sendable (UUID) async throws -> Data
    ) -> AppContainer {
        AppContainer.forTesting(accounts: accounts, defaults: defaults, usageHistory: history, antigravityUsage: usage)
    }

    /// Signs in to `profile`, once `gate` lets the sign-in finish.
    private func signIn(
        _ profile: AntigravityProfile, after gate: HeldResponse? = nil, to account: Account? = nil, in app: AppContainer
    ) -> AddAccountFlow {
        let login = AntigravityStubLogin {
            await gate?.hold()
            return (profile.email ?? "Work", .antigravity(profile))
        }
        let flow = AddAccountFlow(
            store: app.accounts, login: { _, _, _, _ in login },
            replaceCredential: app.signInReplacement.replace(with:for:), signingInAgainTo: account
        )
        if account == nil { flow.choose(.antigravity) } else { flow.startSigningInAgain() }
        return flow
    }

    func testAddReadsOnceAndRelaunchAndScheduledPassesUseOnlyTheCache() async throws {
        let logins = ProviderLogins.forTesting(http: RoutingHTTPClient.signedOut, home: TemporaryHome().url)
        XCTAssertTrue(logins.login(for: .antigravity, method: .oauth, organization: "", domain: .github) is AntigravityLogin)
        let defaults = isolatedDefaults()
        let vault = InMemoryCredentialVault()
        let removed = TestSwitch<[UUID]>([])
        let accounts = AccountStore.forTesting(defaults: defaults, vault: vault, removeProfile: { removed.value.append($0) })
        let reads = TestSwitch<[UUID]>([])
        let read: @Sendable (UUID) async throws -> Data = { id in
            reads.value.append(id)
            return Self.usage
        }
        let app = container(accounts, defaults, usage: read)
        let profile = AntigravityProfile(id: UUID(), email: "work@example.test")
        let flow = signIn(profile, in: app)
        try await waitUntil { flow.isFinished && !app.limitsStore.snapshots.isEmpty }
        let account = try XCTUnwrap(accounts.accounts.first)
        XCTAssertNil(try vault.load(account.id))
        XCTAssertEqual(removed.value, [])
        accounts.rename(account.id, to: "Work")
        let restored = AccountStore.forTesting(defaults: defaults, vault: vault, removeProfile: { removed.value.append($0) })
        let relaunched = container(restored, defaults, usage: read)
        XCTAssertEqual(restored.accounts.first?.antigravityProfile, profile)
        XCTAssertTrue(try UsageReader.read(defaults, token: "antigravity").hasSnapshots)
        XCTAssertNotNil(relaunched.limitsStore.snapshots[account.cardID])
        await relaunched.limitsStore.refreshAll()
        await relaunched.limitsStore.refreshHourlyReads()
        XCTAssertEqual(reads.value, [profile.id])
        await relaunched.limits.refreshNow()
        XCTAssertEqual(reads.value, [profile.id, profile.id])
        try await restored.remove(account.id)
        XCTAssertEqual(removed.value, [profile.id])
    }

    func testNoSnapshotRequestsManualRefreshAndOfflineFailureNeverRetries() async throws {
        let defaults = isolatedDefaults()
        let accounts = AccountStore.forTesting(defaults: defaults)
        let profile = AntigravityProfile(id: UUID(), email: nil)
        let account = await accounts.added(kind: .antigravity, label: "Work", credential: .antigravity(profile))
        let reads = TestSwitch(0)
        let runtime = AccountRuntime(account: account, vault: accounts.credentialVault, antigravityUsage: { _ in
            reads.value += 1
            throw URLError(.notConnectedToInternet)
        })
        let store = LimitsStore.forTesting([runtime], defaults: defaults)
        await store.refreshAll()
        XCTAssertEqual(reads.value, 0)
        XCTAssertNil(store.problem(for: account.cardID))
        XCTAssertTrue(store.stalenessHint(for: account.cardID)?.contains("Refresh") == true)
        await store.refreshAll(force: true)
        await store.refreshAll()
        XCTAssertEqual(reads.value, 1)
        XCTAssertNotNil(store.errorMessage(for: account.cardID))
    }

    func testLegacyRequiresSignInAndKeepsItsPlaceWithoutUsingOldTokensOrReadings() async throws {
        let defaults = isolatedDefaults()
        let vault = AntigravityHookedVault()
        let accounts = AccountStore.forTesting(defaults: defaults, vault: vault)
        let account = await accounts.added(kind: .antigravity, label: "My Google", credential: .oauth(.init(accessToken: "old")))
        AccountSnapshotCache(userDefaults: defaults).save([
            account.cardID: AccountSnapshot(cardID: account.cardID, displayName: "Antigravity", lines: [.percent("Session", 94)])
        ])
        vault.onLoad.value = { _ in throw ProviderError.invalidResponse }
        let reads = TestSwitch<[UUID]>([])
        let app = container(accounts, defaults) { id in
            reads.value.append(id)
            return Self.usage
        }
        XCTAssertTrue(app.limitsStore.problem(for: account.cardID)?.contains("Sign in again") == true)
        XCTAssertNil(app.limitsStore.snapshots[account.cardID])
        XCTAssertFalse(try UsageReader.read(defaults, token: "antigravity").hasSnapshots)
        await app.limitsStore.refreshManualCards()
        XCTAssertTrue(app.limitsStore.backoffs.isEmpty)
        await app.limits.refreshNow()
        XCTAssertTrue(app.limitsStore.problem(for: account.cardID)?.contains("Sign in again") == true)
        XCTAssertEqual(reads.value, [])
        let profile = AntigravityProfile(id: UUID(), email: "work@example.test")
        let sync = accounts.didChange
        accounts.didChange = {
            sync?()
            XCTAssertEqual(try? UsageReader.read(defaults, token: account.cardID).hasSnapshots, false)
        }
        let flow = signIn(profile, to: account, in: app)
        try await waitUntil { flow.isFinished }
        XCTAssertEqual(reads.value, [profile.id])
        XCTAssertEqual(accounts.accounts.map(\.id), [account.id])
        XCTAssertEqual(accounts.accounts.first?.label, "My Google")
        XCTAssertFalse(try XCTUnwrap(app.layout.card(id: account.cardID)).needsAntigravitySignIn)
        XCTAssertNil(app.limitsStore.problem(for: account.cardID))
        XCTAssertTrue(try UsageReader.read(defaults, token: account.cardID).hasSnapshots)
        vault.onLoad.value = nil
        XCTAssertNil(try vault.load(account.id))
    }

    func testSharedProfileRequiresBothAccountsToSignInAgain() async throws {
        let defaults = isolatedDefaults()
        let profile = AntigravityProfile(id: UUID(), email: nil)
        var first = Account(kind: .antigravity, label: "First")
        var second = Account(kind: .antigravity, label: "Second")
        first.antigravityProfile = profile
        second.antigravityProfile = profile
        defaults.set(try JSONEncoder().encode([first, second]), forKey: AccountStore.storageKey)
        let store = AccountStore.forTesting(defaults: defaults, removeProfile: { _ in XCTFail("The profile must stay") })
        XCTAssertEqual(store.accounts.map(\.id), [first.id, second.id])
        for id in [first.id, second.id] {
            let credential = try await store.credential(for: id)
            XCTAssertNil(credential)
        }
        try await store.remove(second.id)
        XCTAssertNil(AccountStore.load(from: defaults).accounts.first?.antigravityProfile)
    }

    func testForeignProfileFieldCannotRedirectKeychainRemoval() async throws {
        let defaults = isolatedDefaults()
        let vault = InMemoryCredentialVault()
        var google = Account(kind: .antigravity, label: "Google")
        google.antigravityProfile = .init(id: UUID(), email: nil)
        var ollama = Account(kind: .ollama, label: "Ollama")
        ollama.antigravityProfile = google.antigravityProfile
        try vault.save(.apiKey("test"), for: ollama.id)
        defaults.set(try JSONEncoder().encode([google, ollama]), forKey: AccountStore.storageKey)
        let store = AccountStore.forTesting(defaults: defaults, vault: vault, removeProfile: { _ in XCTFail("The profile must stay") })
        try await store.remove(ollama.id)
        XCTAssertNil(try vault.load(ollama.id))
        XCTAssertEqual(store.accounts, [google])
    }

    func testRejectedDuplicateAndFailedReplacementDiscardOnlyTheCandidate() async throws {
        let defaults = isolatedDefaults()
        let removed = TestSwitch<[UUID]>([])
        let accounts = AccountStore.forTesting(defaults: defaults, removeProfile: { removed.value.append($0) })
        let current = AntigravityProfile(id: UUID(), email: "work@example.test")
        let account = await accounts.added(kind: .antigravity, label: "Renamed", credential: .antigravity(current))
        let failed = AntigravityProfile(id: UUID(), email: current.email)
        let app = container(accounts, defaults) { id in
            if id == failed.id { throw ProviderError.invalidResponse }
            return Self.usage
        }
        let duplicate = AntigravityProfile(id: UUID(), email: "WORK@example.test")
        let other = AntigravityProfile(id: UUID(), email: "other@example.test")
        let add = signIn(duplicate, in: app)
        try await waitUntil { add.errorMessage != nil }
        let wrong = signIn(other, to: account, in: app)
        try await waitUntil { wrong.errorMessage != nil }
        let invalid = signIn(failed, to: account, in: app)
        try await waitUntil { invalid.errorMessage != nil }
        XCTAssertEqual(accounts.accounts, [account])
        XCTAssertEqual(removed.value, [duplicate.id, other.id, failed.id])

        let valid = AntigravityProfile(id: UUID(), email: current.email)
        let replacement = signIn(valid, to: account, in: app)
        try await waitUntil { replacement.isFinished }
        XCTAssertEqual(removed.value.last, current.id)
        XCTAssertEqual(accounts.accounts.first?.antigravityProfile, valid)
    }

    func testSlowerReplacementCannotOverwriteOrDeleteTheWinningProfile() async throws {
        let defaults = isolatedDefaults()
        let removed = TestSwitch<[UUID]>([])
        let accounts = AccountStore.forTesting(defaults: defaults, removeProfile: { removed.value.append($0) })
        let original = AntigravityProfile(id: UUID(), email: nil)
        let account = await accounts.added(kind: .antigravity, label: "Work", credential: .antigravity(original))
        let slow = AntigravityProfile(id: UUID(), email: nil)
        let fast = AntigravityProfile(id: UUID(), email: nil)
        let validation = HeldResponse()
        let app = container(accounts, defaults) { id in
            if id == slow.id { await validation.hold() }
            return Self.usage
        }
        let first = signIn(slow, to: account, in: app)
        await validation.waitUntilHeld()
        let second = signIn(fast, to: account, in: app)
        try await waitUntil { second.isFinished }
        await validation.release()
        try await waitUntil { first.errorMessage != nil }
        XCTAssertEqual(removed.value, [original.id, slow.id])
        XCTAssertEqual(accounts.accounts.first?.antigravityProfile, fast)
        XCTAssertNotNil(app.limitsStore.snapshots[account.cardID])
    }

    func testFailedRetirementKeepsTheOldProfileAndDiscardsTheCandidate() async throws {
        let defaults = isolatedDefaults()
        let old = AntigravityProfile(id: UUID(), email: nil)
        let removed = TestSwitch<[UUID]>([])
        let accounts = AccountStore.forTesting(defaults: defaults, removeProfile: { id in
            if id == old.id { throw ProviderError.unavailable("Cannot remove the sign-in.") }
            removed.value.append(id)
        })
        let account = await accounts.added(kind: .antigravity, label: "Work", credential: .antigravity(old))
        let app = container(accounts, defaults) { _ in Self.usage }
        let candidate = AntigravityProfile(id: UUID(), email: nil)
        let replacement = signIn(candidate, to: account, in: app)
        try await waitUntil { replacement.errorMessage != nil }
        XCTAssertEqual(removed.value, [candidate.id])
        do {
            try await accounts.remove(account.id)
            XCTFail("The profile could not be removed")
        } catch {}
        XCTAssertEqual(AccountStore.load(from: defaults).accounts, [account])
    }

    func testCancellationAfterLoginAndRemovalDuringValidationLeaveNoProfiles() async throws {
        let defaults = isolatedDefaults()
        let removed = TestSwitch<[UUID]>([])
        let accounts = AccountStore.forTesting(defaults: defaults, removeProfile: { removed.value.append($0) })
        let current = AntigravityProfile(id: UUID(), email: nil)
        let account = await accounts.added(kind: .antigravity, label: "Work", credential: .antigravity(current))
        let validation = HeldResponse()
        let app = container(accounts, defaults) { _ in
            await validation.hold()
            return Self.usage
        }
        let login = HeldResponse()
        let cancelled = AntigravityProfile(id: UUID(), email: nil)
        let add = signIn(cancelled, after: login, in: app)
        await login.waitUntilHeld()
        add.cancel()
        await login.release()
        try await waitUntil { removed.value == [cancelled.id] }

        let candidate = AntigravityProfile(id: UUID(), email: nil)
        let replacement = signIn(candidate, to: account, in: app)
        await validation.waitUntilHeld()
        try await accounts.remove(account.id)
        await validation.release()
        try await waitUntil { !replacement.isWorking }
        XCTAssertEqual(removed.value, [cancelled.id, current.id, candidate.id])
        XCTAssertTrue(accounts.accounts.isEmpty)
        XCTAssertTrue(app.limitsStore.snapshots.isEmpty)
    }

    func testOpeningThePanelRefreshesStaleAntigravity() async throws {
        let defaults = isolatedDefaults()
        let accounts = AccountStore.forTesting(defaults: defaults)
        let profile = AntigravityProfile(id: UUID(), email: "work@example.test")
        let account = await accounts.added(kind: .antigravity, label: "Work", credential: .antigravity(profile))
        AccountSnapshotCache(userDefaults: defaults).save([
            account.cardID: AccountSnapshot(
                cardID: account.cardID, displayName: "Antigravity",
                lines: [.percent("Session", 10)],
                refreshedAt: Date().addingTimeInterval(-(RefreshSetting.panelOpenMaxAge + 5))
            )
        ])
        let reads = TestSwitch<[UUID]>([])
        let app = container(accounts, defaults) { id in
            reads.value.append(id)
            return Self.usage
        }

        app.start()
        defer { app.stop() }
        try await waitUntil { app.limitsStore.lastRefreshAt != nil }
        XCTAssertEqual(reads.value, [], "launch should not spawn the Antigravity CLI automatically")

        app.limits.refreshIfStale(now: app.limitsStore.lastRefreshAt ?? Date())
        try await waitUntil { reads.value == [profile.id] && app.limitsStore.refreshingCardIDs.isEmpty }
        XCTAssertEqual(app.limitsStore.snapshots[account.cardID]?.line(label: "Session"),
                       .percent("Session", 25, periodMs: MetricPeriod.sessionMs))
    }

    private func saveReading(of account: Account, _ profile: AntigravityProfile, at time: Date, in defaults: UserDefaults) {
        var reading = AccountSnapshot(
            cardID: account.cardID, displayName: "Antigravity", lines: [.percent("Session", 10)], refreshedAt: time)
        reading.antigravityProfileID = profile.id
        AccountSnapshotCache(userDefaults: defaults).save([account.cardID: reading])
    }

    func testAPassReadsAntigravityOnlyAfterNewUse() async throws {
        let defaults = isolatedDefaults()
        let accounts = AccountStore.forTesting(defaults: defaults)
        let profile = AntigravityProfile(id: UUID(), email: nil)
        let account = await accounts.added(kind: .antigravity, label: "Work", credential: .antigravity(profile))
        let readAt = Date().addingTimeInterval(-600)
        saveReading(of: account, profile, at: readAt, in: defaults)
        let lastUse = TestSwitch<[Harness: Date]>([:])
        let history = UsageHistoryStore(collector: LastUseCollector(lastUse: lastUse))
        let reads = TestSwitch(0)
        let app = container(accounts, defaults, history: history) { _ in
            reads.value += 1
            return Self.usage
        }
        func pass(_ use: [Harness: Date]) async throws {
            lastUse.value = use
            await history.refresh()
            app.limits.refreshManualLimitsIfUsed()
            try await Task.sleep(for: .milliseconds(50))
            try await waitUntil { app.limitsStore.refreshingCardIDs.isEmpty }
        }

        try await pass([:])
        try await pass([.antigravity: readAt.addingTimeInterval(-60), .claude: Date()])
        XCTAssertEqual(reads.value, 0, "nothing used Antigravity since its limits were read")
        let use = readAt.addingTimeInterval(300)
        try await pass([.antigravity: use])
        XCTAssertEqual(reads.value, 1)
        try await pass([.antigravity: use])
        XCTAssertEqual(reads.value, 1, "the same use is not read twice")
        try await pass([.antigravity: Date()])
        XCTAssertEqual(reads.value, 1, "a reading less than a minute old is kept")
    }

    func testTheRefreshLoopReadsAntigravityThatWasUsedWhileCrossBarWasClosed() async throws {
        let defaults = isolatedDefaults()
        let accounts = AccountStore.forTesting(defaults: defaults)
        let profile = AntigravityProfile(id: UUID(), email: nil)
        let account = await accounts.added(kind: .antigravity, label: "Work", credential: .antigravity(profile))
        saveReading(of: account, profile, at: Date().addingTimeInterval(-600), in: defaults)
        let lastUse = TestSwitch<[Harness: Date]>([.antigravity: Date().addingTimeInterval(-60)])
        let reads = TestSwitch(0)
        let app = container(accounts, defaults, history: UsageHistoryStore(collector: LastUseCollector(lastUse: lastUse))) { _ in
            reads.value += 1
            return Self.usage
        }
        app.start()
        defer { app.stop() }
        try await waitUntil { reads.value == 1 && app.limitsStore.refreshingCardIDs.isEmpty }
    }

    func testSlowAntigravityDoesNotHoldThePanelRefreshPass() async throws {
        let defaults = isolatedDefaults()
        let accounts = AccountStore.forTesting(defaults: defaults)
        let profile = AntigravityProfile(id: UUID(), email: nil)
        let account = await accounts.added(kind: .antigravity, label: "Work", credential: .antigravity(profile))
        AccountSnapshotCache(userDefaults: defaults).save([
            account.cardID: AccountSnapshot(
                cardID: account.cardID, displayName: "Antigravity", lines: [.percent("Session", 10)],
                refreshedAt: Date().addingTimeInterval(-120)
            )
        ])
        let gate = HeldResponse()
        let app = container(accounts, defaults) { _ in
            await gate.hold()
            return Self.usage
        }
        app.start()
        defer { app.stop() }
        try await waitUntil { app.limitsStore.lastRefreshAt != nil }
        let previousPass = try XCTUnwrap(app.limitsStore.lastRefreshAt)

        app.limits.refreshIfStale(now: previousPass.addingTimeInterval(61))
        await gate.waitUntilHeld()
        do {
            try await waitUntil { (app.limitsStore.lastRefreshAt ?? previousPass) > previousPass }
            XCTAssertTrue(app.limitsStore.refreshingCardIDs.contains(account.cardID))
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()
        try await waitUntil { app.limitsStore.refreshingCardIDs.isEmpty }
    }
}

private struct LastUseCollector: UsageCollecting {
    let lastUse: TestSwitch<[Harness: Date]>

    func collect(timeZone: TimeZone, parts: Bool) async throws -> UsageCollection {
        UsageCollection(
            report: UsageReport(rows: [], events: [], skipped: 0, timeZone: timeZone.identifier, updatedAt: Date()),
            local: LocalUsage(lastUse: lastUse.value))
    }
}

private struct AntigravityStubLogin: ProviderLogin {
    let run: @Sendable () async throws -> (label: String, credential: AccountCredential)
    func login(prompt: @Sendable (LoginPrompt) async -> Void, pastedCode: AsyncStream<String>) async throws -> (label: String, credential: AccountCredential) {
        try await run()
    }
}

private final class AntigravityHookedVault: CredentialVault, @unchecked Sendable {
    private let inner = InMemoryCredentialVault()
    let onLoad = TestSwitch<(@Sendable (UUID) throws -> AccountCredential?)?>(nil)
    func load(_ id: UUID) throws -> AccountCredential? {
        if let hook = onLoad.value { return try hook(id) }
        return try inner.load(id)
    }
    func save(_ credential: AccountCredential, for id: UUID) throws { try inner.save(credential, for: id) }
    func update(_ credential: AccountCredential, for id: UUID) throws { try inner.update(credential, for: id) }
    func delete(_ id: UUID) throws { try inner.delete(id) }
}
