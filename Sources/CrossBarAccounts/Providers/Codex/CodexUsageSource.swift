import Foundation

@MainActor
package final class CodexUsageSource: HourlyReading, ResetClaiming {
    private let signIn: AccountSignIn
    private let unsettledClaims: CodexUnsettledClaims
    private var resetCreditsRead = SecondaryRead<HTTPResponse>()
    package private(set) var isClaiming = false

    init(signIn: AccountSignIn, unsettledClaims: CodexUnsettledClaims) {
        self.signIn = signIn
        self.unsettledClaims = unsettledClaims
    }

    package func read(_ credential: AccountCredential) async throws -> ProviderUsage {
        let (tokens, response) = try await signIn.authorizedRead(credential, grant: CodexLogin.refresh) { tokens in
            try await CodexUsageClient(http: signIn.http).fetchUsage(accessToken: tokens.accessToken, accountID: tokens.extras["chatgpt_account_id"])
        }
        let accountID = tokens.extras["chatgpt_account_id"]
        let credits = await resetCredits(after: response, accessToken: tokens.accessToken, accountID: accountID)
        return try CodexUsageMapper.mapUsageResponse(response, resetCredits: credits, now: signIn.now())
    }

    func forgetHourlyReads() {
        resetCreditsRead.forget()
    }

    /// ChatGPT's credits are listed by the shown row, whose expiries are checked against the live count.
    func resetItems(shownExpiries: [Date]) -> [ResetItem] {
        shownExpiries.map { ResetItem(kind: .full, expiresAt: $0, claim: .codexCredit($0)) }
    }

    func claim(_ reset: ResetClaimRef, requestID: String) async -> ResetClaimOutcome {
        guard case .codexCredit(let expiry) = reset else { return .failed(.refused) }
        return await claimCredit(expiringAt: expiry, redeemRequestID: requestID)
    }

    private func resetCredits(after usage: HTTPResponse, accessToken: String, accountID: String?) async -> HTTPResponse? {
        guard usage.isSuccess else { return nil }
        guard resetCreditsRead.isDue(at: signIn.now()) else { return resetCreditsRead.value }
        do {
            let response = try await CodexUsageClient(http: signIn.http).fetchResetCredits(accessToken: accessToken, accountID: accountID)
            resetCreditsRead.record(response.isSuccess ? response : nil, at: signIn.now())
        } catch {
            AppLog.warn(
                LogTag.plugin("codex"),
                "\(signIn.account.cardID) reset-credit fetch failed; retrying in an hour: \(error.localizedDescription)"
            )
            resetCreditsRead.record(nil, at: signIn.now())
        }
        return resetCreditsRead.value
    }

    private func claimCredit(expiringAt expiry: Date, redeemRequestID: String) async -> ResetClaimOutcome {
        guard !isClaiming, !signIn.renewalsStopped else { return .unconfirmed }
        isClaiming = true
        defer { isClaiming = false }
        let tag = LogTag.plugin("codex")
        let cardID = signIn.account.cardID
        var tokens: OAuthTokens
        do {
            tokens = try await signIn.freshTokens(try await signIn.loadCredential(), grant: CodexLogin.refresh)
        } catch {
            AppLog.error(tag, "\(cardID) reset claim: couldn't prepare the claim: \(error.localizedDescription)")
            return .failed(ResetClaimFailure(error))
        }
        let client = CodexUsageClient(http: signIn.http)
        let accountID = tokens.extras["chatgpt_account_id"]
        resetCreditsRead.forget()

        // Reopening the popover gives a retry a new request id. The spent credit may
        // already be missing from the list, so replay the original pair before matching.
        let own = unsettledClaims.claims(of: signIn.account.id, at: signIn.now()).filter { $0.accountID == accountID }
        let pending = own.first { $0.requestID == redeemRequestID }
            ?? own.first { abs($0.expiry.timeIntervalSince(expiry)) < 1 }
        let claim: CodexUnsettledClaims.Claim
        let isRepeat: Bool
        if let pending {
            claim = pending
            isRepeat = true
        } else {
            let list: HTTPResponse
            do {
                (tokens, list) = try await signIn.authorizedRead(.oauth(tokens), grant: CodexLogin.refresh) { tokens in
                    try await client.fetchResetCredits(accessToken: tokens.accessToken, accountID: accountID)
                }
            } catch {
                AppLog.error(tag, "\(cardID) reset claim: credit list fetch failed: \(error.localizedDescription)")
                return .failed(ResetClaimFailure(error))
            }
            if ProviderError.isAuthFailure(list) {
                AppLog.error(tag, "\(cardID) reset claim: credit list fetch rejected (HTTP \(list.statusCode))")
                return .failed(.signInExpired)
            }
            guard list.isSuccess, let body = ProviderParse.jsonObject(list.body) else {
                AppLog.error(tag, "\(cardID) reset claim: credit list fetch failed (HTTP \(list.statusCode))")
                return .failed(.refused)
            }
            guard let matched = CodexUsageMapper.resetCreditID(in: body, expiringAt: expiry) else {
                AppLog.warn(tag, "\(cardID) reset claim: no available credit matches the picked expiry")
                return .noCredit
            }
            let earlier = own.first { $0.creditID == matched }
            isRepeat = earlier != nil
            let requestID = earlier?.requestID ?? unsettledClaims.newRequestID(redeemRequestID)
            claim = .init(requestID: requestID, creditID: matched, accountID: accountID, expiry: expiry)
            guard !signIn.isRetired else { return .failed(.refused) }
            unsettledClaims.add(claim, of: signIn.account.id)
        }

        let response: HTTPResponse
        do {
            response = try await signIn.authorizedRead(.oauth(tokens), grant: CodexLogin.refresh) { tokens in
                try signIn.requireAccount()
                return try await client.consumeResetCredit(
                    accessToken: tokens.accessToken, accountID: accountID,
                    creditID: claim.creditID, redeemRequestID: claim.requestID
                )
            }.response
        } catch {
            AppLog.error(tag, "\(cardID) reset claim: consume request failed: \(error.localizedDescription)")
            return .failed(ResetClaimFailure(error))
        }
        let outcome = CodexUsageMapper.resetClaimOutcome(from: response)
        // A request that was refused as such spent nothing. Any other failure may have.
        let isRefused = [400, 404, 410, 422].contains(response.statusCode)
        if isRefused, isRepeat {
            // The first one may have, though. Only the list tells, and the next claim is made from what it shows.
            unsettledClaims.giveUp(claim, of: signIn.account.id)
            resetCreditsRead.forget()
            ResetClaimOutcome.unconfirmed.log(tag, cardID: cardID, response: response)
            return .unconfirmed
        }
        if outcome == .success || outcome == .nothingToReset || outcome == .noCredit || isRefused {
            unsettledClaims.settle(creditID: claim.creditID, of: signIn.account.id)
        }
        outcome.log(tag, cardID: cardID, response: response)
        return outcome
    }
}
