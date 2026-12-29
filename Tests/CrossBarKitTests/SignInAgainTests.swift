import Foundation
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class SignInAgainTests: XCTestCase {
    fileprivate nonisolated static func usage(_ request: HTTPRequest) -> HTTPResponse {
        if request.headers["Authorization"] == "Bearer rejected" || request.url == CodexLogin.tokenURL {
            return .init(statusCode: 401, headers: [:], body: Data())
        }
        if request.url == CodexUsageClient.usageURL {
            return .init(statusCode: 200, headers: [:], body: Data(#"{"rate_limit":{"primary_window":{"used_percent":42}}}"#.utf8))
        }
        return .init(statusCode: 404, headers: [:], body: Data("{}".utf8))
    }

    func testRejectsNewOAuthCredentialWhenOnlyOldTokenCanReadUsage() async throws {
        let defaults = isolatedDefaults()
        let vault = InMemoryCredentialVault()
        let accounts = AccountStore.forTesting(defaults: defaults, vault: vault)
        let old = AccountCredential.oauth(.init(accessToken: "current", refreshToken: "current-r"))
        let account = await accounts.added(kind: .codex, label: "Work", credential: old)
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults, http: RoutingHTTPClient { Self.usage($0) })
        let refused = AccountCredential.oauth(.init(accessToken: "rejected", refreshToken: "bad-r"))
        do {
            try await container.signInReplacement.replace(with: refused, for: account.cardID)
            XCTFail("Replacement reported success for the provider-rejected access and refresh tokens.")
        } catch {}
        XCTAssertTrue(try vault.load(account.id) == old, "A rejected candidate overwrote the working login.")
    }

    func testAChatGPTSignInWithoutAnEmailIsComparedByItsAccountID() async throws {
        let vault = InMemoryCredentialVault()
        let accounts = AccountStore.forTesting(defaults: isolatedDefaults(), vault: vault)
        func signIn(_ token: String, _ id: String, identity: String? = nil) -> AccountCredential {
            var extras = ["chatgpt_account_id": id]
            extras[OAuthTokens.identityKey] = identity
            return .oauth(.init(accessToken: token, extras: extras))
        }
        let old = signIn("old", "acct-1", identity: "acct-1/me@example.com")
        let account = await accounts.added(kind: .codex, label: "Work", credential: old)
        let container = AppContainer.forTesting(accounts: accounts, defaults: isolatedDefaults(), http: RoutingHTTPClient { Self.usage($0) })
        do {
            try await container.signInReplacement.replace(with: signIn("other", "acct-2"), for: account.cardID)
            XCTFail("Another account was accepted")
        } catch {
            XCTAssertEqual(error.localizedDescription, "That's a different account. Sign in to this one, or use Add New Account.")
        }
        XCTAssertEqual(try vault.load(account.id), old)
        let same = signIn("same", "acct-1")
        try await container.signInReplacement.replace(with: same, for: account.cardID)
        XCTAssertEqual(try vault.load(account.id), same)
    }

    func testAnIdentityThatBecomesKnownDuringTheCheckStillRefusesAnotherAccount() async throws {
        let vault = InMemoryCredentialVault(), check = HeldResponse()
        let accounts = AccountStore.forTesting(defaults: isolatedDefaults(), vault: vault)
        let account = await accounts.added(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "old")))
        let container = AppContainer.forTesting(accounts: accounts, defaults: isolatedDefaults(), http: RoutingHTTPClient { request in
            await check.hold()
            return Self.usage(request)
        })
        func signIn(_ token: String, _ identity: String) -> AccountCredential {
            .oauth(.init(accessToken: token, extras: [OAuthTokens.identityKey: identity]))
        }
        let replace = Task { try await container.signInReplacement.replace(with: signIn("other", "b@example.com"), for: account.cardID) }
        await check.waitUntilHeld()
        let known = signIn("old", "a@example.com")
        try vault.save(known, for: account.id)
        await check.release()
        do {
            try await replace.value
            XCTFail("Another account was accepted")
        } catch {
            XCTAssertEqual(error.localizedDescription, "That's a different account. Sign in to this one, or use Add New Account.")
        }
        XCTAssertEqual(try vault.load(account.id), known)
    }

    func testOnlyASuccessfulSignInAgainLeavesTheAccountPageForTheDefaultTab() async throws {
        let defaults = isolatedDefaults()
        defaults.set(DashboardTab.models.rawValue, forKey: DashboardTab.defaultKey)
        let accounts = AccountStore.forTesting(defaults: defaults)
        let account = await accounts.added(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "expired")))
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults, http: RoutingHTTPClient { Self.usage($0) })
        let popover = container.popover
        popover.openAccounts(account.cardID)
        popover.accountSheet = .signInAgain(cardID: account.cardID)

        _ = try? await container.signInAgain(.oauth(.init(accessToken: "rejected", refreshToken: "bad-r")), for: account.cardID)
        let cancelled = Task { try await container.signInAgain(.oauth(.init(accessToken: "new")), for: account.cardID) }
        cancelled.cancel()
        _ = try? await cancelled.value
        XCTAssertEqual(popover.dashboardTab, .accounts, "A failed or cancelled sign-in left the account's page.")
        XCTAssertEqual(popover.accountPageID, account.cardID)
        XCTAssertEqual(popover.accountSheet, .signInAgain(cardID: account.cardID), "A failed sign-in closed the sheet that shows its error.")

        try await container.signInAgain(.oauth(.init(accessToken: "new")), for: account.cardID)
        XCTAssertEqual(popover.screen, .dashboard, "A successful sign-in stayed on the account's page.")
        XCTAssertEqual(popover.dashboardTab, .models, "A successful sign-in did not open the Default Tab.")
        XCTAssertNil(popover.accountSheet)
        XCTAssertNil(popover.accountPageID)
    }

    func testOldOAuthRenewalCannotOverwriteTheNewSignIn() async throws {
        let defaults = isolatedDefaults()
        let vault = InMemoryCredentialVault()
        let accounts = AccountStore.forTesting(defaults: defaults, vault: vault)
        let old = AccountCredential.oauth(.init(accessToken: "old", refreshToken: "old-r", expiresAt: .distantPast))
        let account = await accounts.added(kind: .codex, label: "Work", credential: old)
        let grant = HeldResponse()
        let http = RoutingHTTPClient { request in
            if request.url == CodexLogin.tokenURL {
                try await grant.holdUntilReleasedOrCancelled()
                return .init(statusCode: 200, headers: [:],
                             body: Data(#"{"access_token":"rotated-old","refresh_token":"rotated-old-r","expires_in":7200}"#.utf8))
            }
            return Self.usage(request)
        }
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults, http: http)
        let oldRefresh = Task { await container.limitsStore.refresh(cardID: account.cardID, force: true) }
        await grant.waitUntilHeld()
        let new = AccountCredential.oauth(.init(accessToken: "new", refreshToken: "new-r"))
        let replacement = Task { try await container.signInReplacement.replace(with: new, for: account.cardID) }
        // Allow a replacement that serializes against the outstanding grant to wait for it.
        for _ in 0..<100 where try vault.load(account.id) != new {
            try await Task.sleep(for: .milliseconds(5))
        }
        await grant.release()
        try await replacement.value
        _ = await oldRefresh.value
        XCTAssertTrue(try vault.load(account.id) == new, "The previous runtime rewrote the same Keychain slot after Sign In Again committed.")
    }

    func testAlreadyStartedCursorKeychainWriteCannotReplaceNewSignIn() async throws {
        let defaults = isolatedDefaults()
        let vault = SlowCursorWriteVault()
        let accounts = AccountStore.forTesting(defaults: defaults, vault: vault)
        let original = AccountCredential.oauth(.init(accessToken: "original", refreshToken: "r", expiresAt: .distantPast))
        let account = await accounts.added(kind: .cursor, label: "Work", credential: original)
        let http = RoutingHTTPClient { request in
            switch request.url {
            case CursorUsageClient.refreshURL:
                .init(statusCode: 200, headers: [:], body: Data(#"{"access_token":"legacy-rotation"}"#.utf8))
            case CursorUsageClient.usageURL:
                .init(statusCode: 200, headers: [:], body: Data(#"{"billingCycleEnd":"1764547200000","billingCycleStart":"1761955200000","enabled":true,"planUsage":{"limit":2000,"remaining":1500,"totalPercentUsed":25}}"#.utf8))
            case CursorUsageClient.planURL:
                .init(statusCode: 200, headers: [:], body: Data(#"{"planInfo":{"planName":"Pro"}}"#.utf8))
            default: .init(statusCode: 404, headers: [:], body: Data("{}".utf8))
            }
        }
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults, http: http)
        let oldRefresh = Task { await container.limitsStore.refresh(cardID: account.cardID, force: true) }
        for _ in 0..<200 where !vault.waiting.value { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(vault.waiting.value)
        let candidate = AccountCredential.oauth(.init(accessToken: "candidate", refreshToken: "candidate-r", expiresAt: .distantFuture))
        let replacement = Task { try await container.signInReplacement.replace(with: candidate, for: account.cardID) }
        for _ in 0..<200 where try vault.load(account.id) != candidate { try await Task.sleep(for: .milliseconds(5)) }
        vault.release.signal()
        try await replacement.value
        _ = await oldRefresh.value
        XCTAssertTrue(try vault.load(account.id) == candidate, "Cursor's old detached Keychain update finished after the new sign-in and overwrote it.")
    }
}

@MainActor
final class SignInAgainClaudeTests: XCTestCase {
    private func login(token: String, identity: String) -> AccountCredential {
        .oauth(.init(accessToken: token, extras: [OAuthTokens.identityKey: identity]))
    }

    private nonisolated static func successfulUsage() -> HTTPResponse {
        HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"five_hour":{"utilization":42}}"#.utf8))
    }

    func testSignInAgainDistinguishesDeniedMissingAndDamagedCredentials() async throws {
        let defaults = isolatedDefaults()
        let vault = FailingVault()
        let accounts = AccountStore.forTesting(defaults: defaults, vault: vault)
        let old = login(token: "old", identity: "old/org")
        let account = await accounts.added(kind: .claude, label: "Work", credential: old)
        let http = RoutingHTTPClient { _ in Self.successfulUsage() }
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults, http: http)
        let new = login(token: "new", identity: "new/org")
        vault.loadError.value = KeychainVaultError.status(errSecInteractionNotAllowed)
        do {
            try await container.signInReplacement.replace(with: new, for: account.cardID)
            XCTFail("Accepted a replacement without checking the saved identity.")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Keychain"))
        }
        vault.loadError.value = nil
        XCTAssertEqual(try vault.load(account.id), old)
        XCTAssertTrue(http.requests.isEmpty)
        try vault.delete(account.id)
        try await container.signInReplacement.replace(with: new, for: account.cardID)
        XCTAssertEqual(try vault.load(account.id), new)
        vault.loadError.value = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "damaged"))
        try await container.signInReplacement.replace(with: old, for: account.cardID)
        vault.loadError.value = nil
        XCTAssertEqual(try vault.load(account.id), old)
    }

    func testARejectedSignInCantPassOnTheSavedTokensRequest() async throws {
        let defaults = isolatedDefaults()
        let vault = InMemoryCredentialVault()
        let accounts = AccountStore.forTesting(defaults: defaults, vault: vault)
        let saved = login(token: "saved", identity: "same-login/same-org")
        let account = await accounts.added(kind: .claude, label: "Work", credential: saved)
        let savedRead = HeldResponse()
        let http = RoutingHTTPClient { request in
            guard request.headers["Authorization"] == "Bearer saved" else { return HTTPResponse(statusCode: 401, headers: [:], body: Data()) }
            await savedRead.hold()
            return Self.successfulUsage()
        }
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults, http: http)

        let refresh = Task { await container.limitsStore.refresh(cardID: account.cardID, force: true) }
        await savedRead.waitUntilHeld()

        let rejected = login(token: "rejected", identity: "same-login/same-org")
        let replacing = Task { try await container.signInReplacement.replace(with: rejected, for: account.cardID) }
        try await waitUntil { http.requests.contains { $0.headers["Authorization"] != "Bearer saved" } }
        await savedRead.release()
        _ = await refresh.value

        let result = await replacing.result
        XCTAssertTrue(http.requests.contains { $0.headers["Authorization"] != "Bearer saved" }, "the new sign-in never asked for itself")
        if case .success = result { XCTFail("a rejected sign-in was accepted on the saved token's answer") }
        XCTAssertEqual(try vault.load(account.id), saved)
    }

    func testSignInAgainHonorsPersisted429ForTheSameClaudeIdentity() async throws {
        let defaults = isolatedDefaults()
        let identity = "a4ae1535-bfe9-4489-a97a-c94672cc313a/1e89475b-246e-4833-86e0-af0c11874681"
        let window = ClaudeRateLimitWindow(until: Date().addingTimeInterval(3600), strikes: 1)
        defaults.set(try JSONEncoder().encode([identity: window]), forKey: ClaudeSessions.storageKey)
        let vault = InMemoryCredentialVault()
        let accounts = AccountStore.forTesting(defaults: defaults, vault: vault)
        let account = await accounts.added(kind: .claude, label: "Work", credential: login(token: "old", identity: identity))
        let http = RoutingHTTPClient { _ in Self.successfulUsage() }
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults, http: http)
        _ = await container.limitsStore.refresh(cardID: account.cardID, force: true)
        XCTAssertTrue(http.requests.isEmpty, "Control: the original runtime must observe the saved hold.")
        _ = try? await container.signInReplacement.replace(with: login(token: "new", identity: identity), for: account.cardID)
        XCTAssertTrue(http.requests.isEmpty, "Signing in again to the same login sent Claude a usage request inside its persisted 429 window.")
    }

    func testClaude429AfterSignInAgainSurvivesRelaunch() async throws {
        let defaults = isolatedDefaults()
        let identity = "claude-person/org"
        let vault = InMemoryCredentialVault()
        let accounts = AccountStore.forTesting(defaults: defaults, vault: vault)
        let account = await accounts.added(kind: .claude, label: "Work", credential: login(token: "old", identity: identity))
        let limited = TestSwitch(false)
        let http = RoutingHTTPClient { _ in
            if limited.value { return HTTPResponse(statusCode: 429, headers: ["retry-after": "3600"], body: Data()) }
            return Self.successfulUsage()
        }
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults, http: http)
        try await container.signInReplacement.replace(with: login(token: "new", identity: identity), for: account.cardID)
        limited.value = true
        _ = await container.limitsStore.refresh(cardID: account.cardID, force: true)
        let requestsBeforeRelaunch = http.requests.count
        XCTAssertEqual(requestsBeforeRelaunch, 3, "the new sign-in's usage and grants reads, then the 429")
        let relaunched = AppContainer.forTesting(accounts: accounts, defaults: defaults, http: http)
        _ = await relaunched.limitsStore.refresh(cardID: account.cardID, force: true)
        XCTAssertEqual(http.requests.count, requestsBeforeRelaunch, "The new runtime's 429 hold did not survive relaunch.")
    }

    func testSignInAgainCannotSilentlyReplaceTheSavedOAuthIdentity() async throws {
        let defaults = isolatedDefaults()
        let vault = InMemoryCredentialVault()
        let accounts = AccountStore.forTesting(defaults: defaults, vault: vault)
        let old = login(token: "work-token", identity: "claude-work-user/work-org")
        let account = await accounts.added(kind: .claude, label: "work@example.test", credential: old)
        let http = RoutingHTTPClient { _ in Self.successfulUsage() }
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults, http: http)
        let personal = login(token: "personal-token", identity: "claude-personal-user/personal-org")
        _ = try? await container.signInReplacement.replace(with: personal, for: account.cardID)
        XCTAssertEqual(accounts.account(cardID: account.cardID)?.label, "work@example.test")
        XCTAssertEqual(try vault.load(account.id)?.identity, old.identity, "A different provider identity now backs the existing work account.")
    }
}

@MainActor
final class AlertLevelTests: XCTestCase {
    func testOnlyEnabledHalfAlertStillFiresWhenAReadCrossesBothThresholds() async {
        let card = AccountCard(id: "test", kind: .claude)
        let descriptor = MetricDescriptor.percent(key: "weekly", card: card, title: "Weekly")
        var sent: [String] = []
        let evaluator = QuotaNotificationEvaluator { id, _, _, _ in
            sent.append(id)
            return true
        }
        for used in [40.0, 95.0, 95.0] {
            await evaluator.evaluate(
                [descriptor],
                data: { _ in MetricReading(title: "Weekly", kind: .percent, used: used, limit: 100) },
                isOn: { $0 == .warning },
                now: Date(),
                cardName: { _ in "Claude" }
            )
        }
        XCTAssertEqual(sent, ["test.\(PaceMilestone.warning.rawValue)"])
    }
}

extension HeldResponse {
    fileprivate func holdUntilReleasedOrCancelled() async throws {
        await withTaskCancellationHandler {
            await hold()
        } onCancel: {
            Task { await self.release() }
        }
        if Task.isCancelled { throw URLError(.cancelled) }
    }
}

private final class RejectCandidateVault: CredentialVault, @unchecked Sendable {
    let inner = InMemoryCredentialVault()
    let rejectCandidate: Bool
    init(rejectCandidate: Bool) { self.rejectCandidate = rejectCandidate }
    func load(_ id: UUID) throws -> AccountCredential? { try inner.load(id) }
    func save(_ credential: AccountCredential, for id: UUID) throws {
        if rejectCandidate, case .oauth(let value) = credential, value.accessToken == "candidate" {
            throw ProviderError.unavailable("Simulated write failure")
        }
        try inner.save(credential, for: id)
    }
    func update(_ credential: AccountCredential, for id: UUID) throws { try inner.update(credential, for: id) }
    func delete(_ id: UUID) throws { try inner.delete(id) }
}

@MainActor
final class SignInAgainRaceTests: XCTestCase {
    func testStuckRenewalAbortsReplacementButFinishesSaving() async throws {
        let grant = HeldResponse()
        let http = RoutingHTTPClient { _ in
            try await grant.holdUntilReleasedOrCancelled()
            return .json(#"{"access_token":"new","refresh_token":"rotated"}"#)
        }
        let vault = InMemoryCredentialVault()
        let account = Account(kind: .codex, label: "Work")
        let expired = AccountCredential.oauth(.init(accessToken: "old", refreshToken: "old-r", expiresAt: .distantPast))
        try vault.save(expired, for: account.id)
        let runtime = AccountRuntime(account: account, vault: vault, http: http)
        let renewal = Task { try await runtime.signIn.freshTokens(expired, grant: CodexLogin.refresh) }
        await grant.waitUntilHeld()
        let fallback = Task {
            try await Task.sleep(for: .seconds(1))
            XCTFail("Still waiting for the grant")
            await grant.release()
        }
        defer { fallback.cancel() }
        do {
            try await runtime.signIn.stopRenewals(timeout: 0.02)
            XCTFail("Allowed replacement before the grant returned")
        } catch {
            XCTAssertFalse(runtime.signIn.renewalsStopped)
        }
        await grant.release()
        _ = try await renewal.value
        guard case .oauth(let saved)? = try vault.load(account.id) else { return XCTFail("Missing sign-in") }
        XCTAssertEqual(saved.refreshToken, "rotated")
    }

    func testAGrantUnderwayIsSavedBeforeTheReplacementGoesOn() async throws {
        let grant = HeldResponse()
        let http = RoutingHTTPClient { _ in
            try await grant.holdUntilReleasedOrCancelled()
            return .json(#"{"access_token":"new","refresh_token":"rotated"}"#)
        }
        let vault = InMemoryCredentialVault()
        let account = Account(kind: .codex, label: "Work")
        let expired = AccountCredential.oauth(.init(accessToken: "old", refreshToken: "old-r", expiresAt: .distantPast))
        try vault.save(expired, for: account.id)
        let runtime = AccountRuntime(account: account, vault: vault, http: http)
        let renewal = Task { try await runtime.signIn.freshTokens(expired, grant: CodexLogin.refresh) }
        await grant.waitUntilHeld()
        let stop = Task { try await runtime.signIn.stopRenewals() }
        try await waitUntil { runtime.signIn.renewalsStopped }
        await grant.release()
        try await stop.value
        guard case .oauth(let saved)? = try vault.load(account.id) else { return XCTFail("Missing sign-in") }
        XCTAssertEqual(saved.refreshToken, "rotated")
        _ = try await renewal.value

        await runtime.signIn.saveRenewal(.init(accessToken: "late"))
        XCTAssertEqual(try vault.load(account.id), .oauth(saved))
    }

    func testAReplacementIsNotAProvidersRefusal() {
        XCTAssertEqual(RefreshFailure(error: SignInIsChanging()).kind, .postponed)
    }

    func testStoppedRuntimeCannotStartAnotherGrant() async throws {
        let http = RoutingHTTPClient { _ in .json("", status: 401) }
        let runtime = AccountRuntime(account: Account(kind: .codex, label: "Work"), vault: InMemoryCredentialVault(), http: http)
        try await runtime.signIn.stopRenewals()
        let expired = AccountCredential.oauth(.init(accessToken: "old", refreshToken: "old-r", expiresAt: .distantPast))
        do {
            _ = try await runtime.signIn.freshTokens(expired, grant: CodexLogin.refresh)
            XCTFail("Renewed a sign-in that is being replaced.")
        } catch {
            XCTAssertEqual(error.localizedDescription, "This account’s sign-in is changing. Try again.")
        }
        XCTAssertTrue(http.requests.isEmpty)
    }

    func testResumeRetriesAnUnsavedGrantImmediately() async throws {
        let vault = FailingVault()
        let account = Account(kind: .codex, label: "Work")
        try vault.save(.oauth(.init(accessToken: "old")), for: account.id)
        let runtime = AccountRuntime(account: account, vault: vault)
        vault.updateError.value = KeychainVaultError.status(errSecInteractionNotAllowed)
        let rotated = OAuthTokens(accessToken: "new", refreshToken: "rotated")
        await runtime.signIn.saveRenewal(rotated)
        try await runtime.signIn.stopRenewals()
        vault.updateError.value = nil
        await runtime.signIn.resumeRenewals()
        XCTAssertEqual(try vault.load(account.id), .oauth(rotated))
    }

    func testCancelledSignInAgainDoesNotCommitWhileRetiringOldRuntime() async throws {
        try await exercise(rejectCandidate: false)
    }

    func testFailedReplacementKeepsAlreadyRotatedOriginalCredential() async throws {
        try await exercise(rejectCandidate: true)
    }

    private func exercise(rejectCandidate: Bool) async throws {
        let defaults = isolatedDefaults()
        let vault = RejectCandidateVault(rejectCandidate: rejectCandidate)
        let accounts = AccountStore.forTesting(defaults: defaults, vault: vault)
        let original = AccountCredential.oauth(.init(accessToken: "original", refreshToken: "original-r", expiresAt: .distantPast))
        let account = await accounts.added(kind: .codex, label: "Work", credential: original)
        let grant = HeldResponse()
        let alreadyRotated = TestSwitch(false)
        let http = RoutingHTTPClient { request in
            if request.url == CodexLogin.tokenURL {
                if alreadyRotated.value {
                    return .init(statusCode: 400, headers: [:], body: Data(#"{"error":"invalid_grant"}"#.utf8))
                }
                alreadyRotated.value = true
                try await grant.holdUntilReleasedOrCancelled()
                return .init(statusCode: 200, headers: [:], body: Data(#"{"access_token":"rotated","refresh_token":"rotated-r","expires_in":7200}"#.utf8))
            }
            return SignInAgainTests.usage(request)
        }
        let runtime = AccountRuntime(account: account, vault: vault, http: http)
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults, http: http, makeRuntime: { _ in runtime })
        let oldRefresh = Task { await container.limitsStore.refresh(cardID: account.cardID, force: true) }
        await grant.waitUntilHeld()
        let candidate = AccountCredential.oauth(.init(accessToken: "candidate", refreshToken: "candidate-r"))
        let replacement = Task { try await container.signInReplacement.replace(with: candidate, for: account.cardID) }
        for _ in 0..<200 where !runtime.signIn.renewalsStopped { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(runtime.signIn.renewalsStopped, "Probe did not reach stopRenewals.")
        if !rejectCandidate { replacement.cancel() }
        await grant.release()
        _ = await replacement.result
        let restarted = AccountRuntime(account: account, vault: vault, http: http)
        guard case .oauth(let saved) = try await restarted.signIn.loadCredential() else { return XCTFail("Missing sign-in") }
        XCTAssertEqual(saved.refreshToken, "rotated-r")
        _ = await oldRefresh.value
        if !rejectCandidate {
            XCTAssertTrue(try vault.load(account.id) != candidate, "Cancelled sign-in still committed the candidate.")
            return
        }
        let recheck = await container.limitsStore.refresh(cardID: account.cardID, force: true)
        XCTAssertEqual(recheck, .refreshed, """
        The original refresh token had been rotated and the candidate's save failed; \
        the next poll must use the valid retained grant.
        """)
        XCTAssertEqual(http.requests.filter { $0.url == CodexLogin.tokenURL }.count, 1, "The old runtime retried a spent refresh token.")
        guard case .oauth(let kept)? = try vault.load(account.id) else { return XCTFail("The retained grant was lost.") }
        XCTAssertEqual(kept.refreshToken, "rotated-r", "The grant kept while renewals were stopped was not saved once they resumed.")
    }
}

private final class SlowCursorWriteVault: CredentialVault, @unchecked Sendable {
    let inner = InMemoryCredentialVault()
    let waiting = TestSwitch(false)
    let release = DispatchSemaphore(value: 0)
    func load(_ id: UUID) throws -> AccountCredential? { try inner.load(id) }
    func save(_ credential: AccountCredential, for id: UUID) throws { try inner.save(credential, for: id) }
    func update(_ credential: AccountCredential, for id: UUID) throws {
        if case .oauth(let old) = credential, old.accessToken == "legacy-rotation" {
            waiting.value = true
            _ = release.wait(timeout: .now() + 5)
        }
        try inner.update(credential, for: id)
    }
    func delete(_ id: UUID) throws { try inner.delete(id) }
}

extension SignInAgainRaceTests {}
