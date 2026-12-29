import Foundation
import Security
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class OAuthRefreshPersistenceTests: XCTestCase {
    func testCodexRefreshPersistsTheNewAccessTokenAndUsesIt() async throws {
        let account = Account(kind: .codex, label: "ChatGPT")
        let vault = InMemoryCredentialVault()
        try vault.save(
            .oauth(OAuthTokens(accessToken: "old-access", refreshToken: "codex-refresh", expiresAt: .distantPast)),
            for: account.id
        )
        let http = RoutingHTTPClient { request in
            switch request.url {
            case CodexLogin.tokenURL:
                HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"access_token":"new-access","expires_in":3600}"#.utf8))
            case CodexUsageClient.usageURL:
                HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"rate_limit":{"primary_window":{"used_percent":42}}}"#.utf8))
            default:
                HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }
        let runtime = AccountRuntime(account: account, vault: vault, http: http)

        _ = try await runtime.refresh().get()

        let tokenRequest = try XCTUnwrap(http.requests.first { $0.url == CodexLogin.tokenURL })
        XCTAssertEqual(String(decoding: tokenRequest.body ?? Data(), as: UTF8.self),
                       "grant_type=refresh_token&client_id=\(CodexLogin.clientID.urlFormEncoded)&refresh_token=codex-refresh")
        let usageRequests = http.requests.filter { $0.url == CodexUsageClient.usageURL }
        XCTAssertFalse(usageRequests.isEmpty)
        XCTAssertTrue(usageRequests.allSatisfy { $0.headers["Authorization"] == "Bearer new-access" }, "\(usageRequests)")
        guard case .oauth(let saved)? = try vault.load(account.id) else {
            return XCTFail("Expected the refreshed OAuth credential in the vault")
        }
        XCTAssertEqual(saved.accessToken, "new-access")
        XCTAssertEqual(saved.refreshToken, "codex-refresh")
    }

    func testOutageWhileRenewingEarlyKeepsTheStillValidToken() async throws {
        let now = Date()
        let account = Account(kind: .codex, label: "ChatGPT")
        let vault = InMemoryCredentialVault()
        let stored = AccountCredential.oauth(
            OAuthTokens(accessToken: "old-access", refreshToken: "codex-refresh", expiresAt: now.addingTimeInterval(120))
        )
        try vault.save(stored, for: account.id)
        let http = RoutingHTTPClient { request in
            switch request.url {
            case CodexLogin.tokenURL:
                HTTPResponse(statusCode: 503, headers: [:], body: Data())
            case CodexUsageClient.usageURL:
                HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"rate_limit":{"primary_window":{"used_percent":42}}}"#.utf8))
            default:
                HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }
        let runtime = AccountRuntime(account: account, vault: vault, http: http, now: { now })

        _ = try await runtime.refresh().get()

        XCTAssertEqual(http.requests.filter { $0.url == CodexLogin.tokenURL }.count, 1)
        let usageRequests = http.requests.filter { $0.url == CodexUsageClient.usageURL }
        XCTAssertFalse(usageRequests.isEmpty)
        XCTAssertTrue(usageRequests.allSatisfy { $0.headers["Authorization"] == "Bearer old-access" }, "\(usageRequests)")
        XCTAssertEqual(try vault.load(account.id), stored)
    }

    func testAFailedRenewalKeepsTheStoredSignInAndReadsAsItsCause() async throws {
        let cases: [(answer: @Sendable () throws -> HTTPResponse, message: (ProviderKind) -> String?, kind: RefreshFailure.Kind?)] = [
            ({ .json(#"{"error":"invalid_grant"}"#, status: 400) }, { ProviderError.signInExpired($0).localizedDescription }, nil),
            ({ .json(#"{"error":"invalid_grant"}"#, status: 401) }, { ProviderError.signInExpired($0).localizedDescription }, nil),
            ({ .json(#"{"error":"invalid_grant"}"#, status: 403) }, { ProviderError.signInExpired($0).localizedDescription }, nil),
            ({ .json(#"{"error":"invalid_request"}"#, status: 400) }, { _ in ProviderError.requestFailed(400).localizedDescription }, .refused),
            ({ .json("<html>Service Unavailable</html>", status: 503) }, { _ in ProviderError.requestFailed(503).localizedDescription }, .refused),
            (
                { HTTPResponse(statusCode: 429, headers: ["retry-after": "120"], body: Data()) },
                { _ in ProviderError.rateLimited(retryAfter: 120).localizedDescription }, .rateLimited(retryAfter: 120)
            ),
            ({ throw URLError(.notConnectedToInternet) }, { _ in nil }, .offline),
            ({ .json(#"{"token_type":"Bearer"}"#) }, { _ in ProviderError.invalidResponse.localizedDescription }, nil)
        ]
        let renewals: [(kind: ProviderKind, tokenURL: URL)] = [
            (.claude, ClaudeLogin.tokenURL),
            (.codex, CodexLogin.tokenURL)
        ]
        for (index, (answer, message, failureKind)) in cases.enumerated() {
            for (kind, tokenURL) in renewals {
                let account = Account(kind: kind, label: "Personal")
                let vault = InMemoryCredentialVault()
                let stored = AccountCredential.oauth(
                    OAuthTokens(accessToken: "old-access", refreshToken: "old-refresh", expiresAt: .distantPast)
                )
                try vault.save(stored, for: account.id)
                let http = RoutingHTTPClient { _ in try answer() }

                let failure = await AccountRuntime(account: account, vault: vault, http: http).refresh().failure

                XCTAssertEqual(http.requests.map(\.url), [tokenURL], "case \(index) \(kind)")
                XCTAssertEqual(try vault.load(account.id), stored, "case \(index) \(kind)")
                if let expected = message(kind) { XCTAssertEqual(failure?.message, expected, "case \(index) \(kind)") }
                if let failureKind { XCTAssertEqual(failure?.kind, failureKind, "case \(index) \(kind)") }
            }
        }
    }

    func testConcurrentRenewalsForOneAccountSendItsRefreshTokenOnce() async throws {
        let account = Account(kind: .claude, label: "Claude")
        let vault = InMemoryCredentialVault()
        let expired = AccountCredential.oauth(OAuthTokens(accessToken: "old-access", refreshToken: "old-refresh", expiresAt: .distantPast))
        try vault.save(expired, for: account.id)
        let renewal = HeldResponse()
        let http = RoutingHTTPClient { _ in
            await renewal.hold()
            return .json(#"{"access_token":"new-access","refresh_token":"rotated-refresh","expires_in":3600}"#)
        }
        let runtime = AccountRuntime(account: account, vault: vault, http: http)

        let first = Task { try await runtime.signIn.freshTokens(expired, grant: ClaudeLogin.refresh) }
        await renewal.waitUntilHeld()
        let second = Task { try await runtime.signIn.freshTokens(expired, grant: ClaudeLogin.refresh) }
        await Task.yield()
        await renewal.release()

        let tokens = try await [first.value, second.value]
        XCTAssertEqual(tokens.map(\.accessToken), ["new-access", "new-access"])
        XCTAssertEqual(http.requests.map(\.url), [ClaudeLogin.tokenURL], "the second caller waits for the first renewal")
    }

    func testALate401AfterAnotherRenewalRetriesWithTheStoredTokens() async throws {
        let account = Account(kind: .claude, label: "Claude")
        let vault = InMemoryCredentialVault()
        let old = AccountCredential.oauth(OAuthTokens(accessToken: "old-access", refreshToken: "old-refresh"))
        try vault.save(old, for: account.id)
        let http = RoutingHTTPClient { _ in .json(#"{"access_token":"new-access","refresh_token":"rotated-refresh","expires_in":3600}"#) }
        let runtime = AccountRuntime(account: account, vault: vault, http: http)
        let read: (OAuthTokens) async throws -> HTTPResponse = { tokens in
            .json("{}", status: tokens.accessToken == "old-access" ? 401 : 200)
        }

        _ = try await runtime.signIn.authorizedRead(old, grant: ClaudeLogin.refresh, read: read)
        let late = try await runtime.signIn.authorizedRead(old, grant: ClaudeLogin.refresh, read: read)

        XCTAssertEqual(late.response.statusCode, 200)
        XCTAssertEqual(late.tokens.accessToken, "new-access")
        XCTAssertEqual(http.requests.map(\.url), [ClaudeLogin.tokenURL], "the old refresh token is sent once")
    }

    func testClaudeIdentityWriteBackKeepsATokenRenewedDuringTheProfileRead() async throws {
        let account = Account(kind: .claude, label: "Claude")
        let vault = InMemoryCredentialVault()
        try vault.save(.oauth(OAuthTokens(accessToken: "old-access", refreshToken: "old-refresh")), for: account.id)
        let profile = HeldResponse()
        let http = RoutingHTTPClient { request in
            guard request.url.path == "/api/oauth/profile" else { return HTTPResponse(statusCode: 404, headers: [:], body: Data()) }
            await profile.hold()
            return .json(#"{"account":{"uuid":"acct"},"organization":{"uuid":"org"}}"#)
        }
        let runtime = AccountRuntime(account: account, vault: vault, http: http)
        let renewed = OAuthTokens(accessToken: "new-access", refreshToken: "rotated-refresh")

        let hourly = Task { await runtime.refreshHourlyReads(of: AccountSnapshot(cardID: account.cardID, displayName: "Claude", lines: [])) }
        await profile.waitUntilHeld()
        try vault.save(.oauth(renewed), for: account.id)
        await profile.release()
        _ = await hourly.value

        var identified = renewed
        identified.extras[OAuthTokens.identityKey] = "acct/org"
        XCTAssertEqual(try vault.load(account.id), .oauth(identified))
    }

    func testTheIdentityIsNotWrittenOverANewerSignInOrOnceRenewalsStop() async throws {
        let account = Account(kind: .claude, label: "Claude")
        let read = OAuthTokens(accessToken: "old-access", refreshToken: "old-refresh")
        let renewed = OAuthTokens(accessToken: "new-access", refreshToken: "rotated-refresh")
        for stops in [false, true] {
            let vault = HeldVault()
            try vault.save(.oauth(read), for: account.id)
            let signIn = AccountRuntime(account: account, vault: vault, http: RoutingHTTPClient.signedOut).signIn
            vault.held.value = [.update]
            let save = Task { try await signIn.replaceCredential(.oauth(stops ? read : renewed)) }
            try await waitUntil { vault.waiting.value }
            // It reads the old sign-in, then waits behind the other write.
            let identity = Task { try await signIn.addIdentity("acct/org") }
            try await Task.sleep(for: .milliseconds(50))
            let stopping = Task { if stops { try await signIn.stopRenewals() } }
            for _ in 0..<200 where stops && !signIn.renewalsStopped { await Task.yield() }
            vault.release()
            try await save.value
            try await identity.value
            try await stopping.value
            XCTAssertEqual(try vault.peek(account.id), .oauth(stops ? read : renewed), "stops = \(stops)")
        }
    }

    func testARenewalTheKeychainRefusesIsUsedAndSavedOnTheNextLoad() async throws {
        let renewals: [(ProviderKind, @MainActor (AccountRuntime, OAuthTokens) async throws -> OAuthTokens)] = [
            (.claude, { try await $0.signIn.freshTokens(.oauth($1), grant: ClaudeLogin.refresh) }),
            (.codex, { try await $0.signIn.freshTokens(.oauth($1), grant: CodexLogin.refresh) })
        ]
        for (kind, renew) in renewals {
            let account = Account(kind: kind, label: "Personal")
            let vault = FailingVault()
            let old = OAuthTokens(accessToken: "old-access", refreshToken: "old-refresh", expiresAt: .distantPast)
            try vault.save(.oauth(old), for: account.id)
            let http = RoutingHTTPClient { _ in .json(#"{"access_token":"new-access","refresh_token":"rotated-refresh","expires_in":3600}"#) }
            let runtime = AccountRuntime(account: account, vault: vault, http: http)

            vault.updateError.value = KeychainVaultError.status(errSecInteractionNotAllowed)
            let renewed = try await renew(runtime, old)
            vault.updateError.value = nil
            let next = try await runtime.signIn.loadCredential()

            XCTAssertEqual(renewed.accessToken, "new-access", "\(kind)")
            XCTAssertEqual(next, .oauth(renewed), "\(kind): the next pass uses the renewed sign-in, not the spent refresh token")
            XCTAssertEqual(try vault.load(account.id), .oauth(renewed), "\(kind): and saves it once the Keychain takes it")
        }
    }

    func testAnEarlyRenewalTheProviderRateLimitsWaitsOutItsRetryAfter() async throws {
        let renewals: [(ProviderKind, TimeInterval, @MainActor (AccountRuntime, OAuthTokens) async throws -> OAuthTokens)] = [
            (.claude, 120, { try await $0.signIn.freshTokens(.oauth($1), grant: ClaudeLogin.refresh) }),
            (.codex, 120, { try await $0.signIn.freshTokens(.oauth($1), grant: CodexLogin.refresh) })
        ]
        for (kind, expiresIn, renew) in renewals {
            let start = Date()
            let clock = TestSwitch(start)
            let account = Account(kind: kind, label: "Personal")
            let vault = InMemoryCredentialVault()
            let current = OAuthTokens(accessToken: "old-access", refreshToken: "old-refresh", expiresAt: start.addingTimeInterval(expiresIn))
            try vault.save(.oauth(current), for: account.id)
            let http = RoutingHTTPClient { _ in HTTPResponse(statusCode: 429, headers: ["retry-after": "60"], body: Data()) }
            let runtime = AccountRuntime(account: account, vault: vault, http: http, now: { clock.value })

            _ = try await renew(runtime, current)
            _ = try await renew(runtime, current)
            XCTAssertEqual(http.requests.count, 1, "\(kind): no early renewal inside the Retry-After")
            clock.value = start.addingTimeInterval(61)
            let tokens = try await renew(runtime, current)

            XCTAssertEqual(tokens, current, "\(kind)")
            XCTAssertEqual(http.requests.count, 2, "\(kind): asked again once the Retry-After passed")
        }
    }
}
