import Foundation

@MainActor
final class ZAIUsageSource: SnapshotRestoring, HourlyReading, ResetClaiming {
    private let signIn: AccountSignIn
    private var subscriptionRead = SecondaryRead<Data>()
    private var resetsRead = SecondaryRead<[ZAIReset]>()
    /// How often a claim made the reset list out of date.
    private var resetsChanged = 0
    /// The plan last saved, shown until a plan read of this launch has answered.
    private var restoredPlan: String?

    init(signIn: AccountSignIn) {
        self.signIn = signIn
    }

    func read(_ credential: AccountCredential) async throws -> ProviderUsage {
        guard case .apiKey(let key) = credential else { throw ProviderError.invalidResponse }
        let client = ZAIUsageClient(http: signIn.http)
        let quota = try await client.fetchQuota(apiKey: key)
        try ProviderError.requireSuccess(quota, kind: .zai)
        if subscriptionRead.isDue(at: signIn.now()) {
            subscriptionRead.record((try? await client.fetchSubscription(apiKey: key))?.statedBody, at: signIn.now())
        }
        var usage = try ZAIUsageMapper.map(quotaBody: quota.body, subscriptionBody: subscriptionRead.value)
        if subscriptionRead.value == nil { usage.plan = restoredPlan }
        if let resets = await resets(apiKey: key) {
            usage.lines.append(ZAIResetsMapper.line(resets))
        }
        return usage
    }

    func restore(_ snapshot: AccountSnapshot) {
        restoredPlan = snapshot.plan
    }

    func forgetHourlyReads() {
        subscriptionRead.forget()
        resetsRead.forget()
    }

    func resetItems(shownExpiries: [Date]) -> [ResetItem] {
        ZAIResetsMapper.items(unexpiredResets ?? [])
    }

    func claim(_ reset: ResetClaimRef, requestID: String) async -> ResetClaimOutcome {
        guard case .zai(let reset) = reset else { return .failed(.refused) }
        return await spend(reset, requestID: requestID)
    }

    /// Reads the banked resets at most once an hour. A failure here only costs the Limit Resets row,
    /// never the meters.
    private func resets(apiKey: String) async -> [ZAIReset]? {
        guard resetsRead.isDue(at: signIn.now()) else { return unexpiredResets }
        let changed = resetsChanged
        do {
            resetsRead.record(try await readResets(apiKey: apiKey), at: signIn.now())
        } catch {
            AppLog.warn(
                LogTag.plugin("zai"),
                "\(signIn.account.cardID) reset list fetch failed; retrying in an hour: \(error.localizedDescription)"
            )
            resetsRead.record(nil, at: signIn.now())
        }
        // A list asked for before a claim can still show the reset it used.
        if changed != resetsChanged { resetsRead.forget() }
        return unexpiredResets
    }

    /// The last list read, less the resets that have expired since.
    private var unexpiredResets: [ZAIReset]? {
        resetsRead.value?.filter { $0.expiresAt > signIn.now() }
    }

    /// Spends exactly the record the user confirmed, and only while it is still its window's earliest.
    /// Anything else answers `noCredit`, and the refresh after it shows the list to confirm again. A
    /// request whose answer never arrives is not retried. The post-claim refresh rereads the list.
    private func spend(_ reset: ZAIReset, requestID: String) async -> ResetClaimOutcome {
        let tag = LogTag.plugin("zai")
        let cardID = signIn.account.cardID
        let apiKey: String
        let current: [ZAIReset]
        do {
            guard case .apiKey(let key) = try await signIn.loadCredential() else { throw ProviderError.invalidResponse }
            apiKey = key
            current = try await readResets(apiKey: apiKey)
        } catch {
            AppLog.error(tag, "\(cardID) reset claim: couldn't read the reset list: \(error.localizedDescription)")
            return .failed(ResetClaimFailure(error))
        }
        guard current.first(where: { $0.window == reset.window }) == reset else {
            AppLog.warn(tag, "\(cardID) reset claim: the confirmed reset is no longer its window's earliest")
            forgetResets()
            return .noCredit
        }

        let response: HTTPResponse
        do {
            try signIn.requireAccount()
            response = try await ZAIUsageClient(http: signIn.http).useReset(reset, requestID: requestID, apiKey: apiKey)
        } catch {
            AppLog.error(tag, "\(cardID) reset claim: request failed: \(error.localizedDescription)")
            return .failed(ResetClaimFailure(error))
        }
        let outcome = ZAIResetsMapper.claimOutcome(from: response)
        outcome.log(tag, cardID: cardID, response: response)
        if outcome == .success { forgetResets() }
        return outcome
    }

    private func forgetResets() {
        resetsChanged += 1
        resetsRead.forget()
    }

    private func readResets(apiKey: String) async throws -> [ZAIReset] {
        let response = try await ZAIUsageClient(http: signIn.http).fetchResets(apiKey: apiKey)
        try ProviderError.requireSuccess(response, kind: .zai)
        return try ZAIResetsMapper.resets(from: response.body, now: signIn.now())
    }
}
