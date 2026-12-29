import Foundation

@MainActor
final class CursorUsageSource: SnapshotRestoring, HourlyReading {
    private let signIn: AccountSignIn
    private var planRead = SecondaryRead<String>()
    private var membershipRead = SecondaryRead<String>()
    private var mergedRead = SecondaryRead<Bool>()
    /// The plan last saved, shown until a plan read of this launch has answered.
    private var restoredPlan: String?

    init(signIn: AccountSignIn) {
        self.signIn = signIn
    }

    func read(_ credential: AccountCredential) async throws -> ProviderUsage {
        guard case .oauth(var stored) = credential else { throw ProviderError.invalidResponse }
        let hadExpiry = stored.expiresAt != nil
        stored.expiresAt = stored.expiresAt ?? ProviderParse.jwtExpiry(stored.accessToken)
        let client = CursorUsageClient(http: signIn.http)
        let (tokens, response) = try await signIn.authorizedRead(
            .oauth(stored), grant: CursorLogin.refresh, renewWithin: CursorLogin.renewalLead,
            renewsOn: ProviderError.isAuthFailure
        ) { tokens in
            try await client.fetchUsage(accessToken: tokens.accessToken)
        }
        // A renewal saves its own tokens; otherwise the expiry read from the JWT is saved here.
        if !hadExpiry, tokens.expiresAt != nil, tokens.accessToken == stored.accessToken {
            try await signIn.replaceCredential(.oauth(tokens))
        }
        let usage = try ProviderError.requireSuccessJSON(response, kind: .cursor)
        return try await cursorUsage(usage, client: client, accessToken: tokens.accessToken)
    }

    func restore(_ snapshot: AccountSnapshot) {
        restoredPlan = snapshot.plan
    }

    func forgetHourlyReads() {
        planRead.forget()
        membershipRead.forget()
        mergedRead.forget()
    }

    private func cursorUsage(_ usage: [String: Any], client: CursorUsageClient, accessToken: String) async throws -> ProviderUsage {
        var summary: [String: Any]?
        var summaryWasRead = false
        func readSummary() async -> [String: Any]? {
            if !summaryWasRead {
                summaryWasRead = true
                summary = await optionalJSON("usage-summary") { try await client.fetchUsageSummary(accessToken: accessToken) }
            }
            return summary
        }

        if planRead.isDue(at: signIn.now()) {
            let plan = await optionalJSON("plan") { try await client.fetchPlan(accessToken: accessToken) }
            let fresh = plan
                .flatMap { ($0["planInfo"] as? [String: Any])?["planName"] as? String }
                .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty }
            // Only this read says whether the account is merged, so until one has answered it is asked every pass.
            if plan != nil || mergedRead.value != nil {
                planRead.record(fresh, at: signIn.now())
                mergedRead.record(plan.map { $0["isMerged"] as? Bool == true }, at: signIn.now())
            }
        }
        if membershipRead.isDue(at: signIn.now()) {
            membershipRead.record(CursorUsageMapper.membershipType(in: await readSummary()), at: signIn.now())
        }
        let planName = planRead.value
        let isMerged = mergedRead.value == true
        let membership = membershipRead.value
        let isOrgSeat = membership.map(CursorUsageMapper.orgMembershipTypes.contains) ?? false
        let displayPlanName = CursorUsageMapper.resolvedPlanName(planInfoName: planName, membershipType: membership)
        let facts = CursorPlanUsageFacts(usage: usage)
        let fallback = CursorUsageMapper.shouldUseRequestBasedFallback(facts: facts, planName: isOrgSeat ? membership : planName)

        var mapped: ProviderUsage
        if fallback.shouldFallback {
            mapped = try CursorUsageSummaryMapper.map(
                summary: await readSummary(),
                requestUsage: await optionalJSON("request-based usage") { try await client.fetchRequestBasedUsage(accessToken: accessToken) },
                planName: displayPlanName,
                unavailableMessage: fallback.message
            )
        } else if facts.shouldTryGenericRequestFallback,
                  let requestUsage = await optionalJSON("request-based usage", { try await client.fetchRequestBasedUsage(accessToken: accessToken) }),
                  let requestBased = try? CursorUsageSummaryMapper.map(
                      summary: nil, requestUsage: requestUsage, planName: displayPlanName, unavailableMessage: ""
                  ) {
            mapped = requestBased
        } else if isMerged {
            mapped = try CursorUsageMapper.mapUsage(
                usage: usage,
                planName: planName,
                creditGrants: nil,
                stripeBalanceCents: 0,
                unified: CursorUnifiedBilling(
                    creditBalance: await optionalJSON("credit balance") {
                        try await client.fetchComplatCreditBalance(accessToken: accessToken)
                    },
                    usageStatus: await optionalJSON("usage status") { try await client.fetchUsageStatus(accessToken: accessToken) }
                )
            )
            mapped.plan = CursorUsageMapper.resolvedPlanLabel(planInfoName: planName, membershipType: membership)
        } else {
            let stripe = await optionalJSON("prepaid-balance") { try await client.fetchStripeBalance(accessToken: accessToken) }
            mapped = try CursorUsageMapper.mapUsage(
                usage: usage,
                planName: planName,
                creditGrants: await optionalJSON("credit-grants") { try await client.fetchCredits(accessToken: accessToken) },
                stripeBalanceCents: CursorUsageMapper.stripeBalanceCents(from: stripe)
            )
            mapped.plan = CursorUsageMapper.resolvedPlanLabel(planInfoName: planName, membershipType: membership)
            let needsOnDemand = !mapped.lines.contains { $0.label == "On-demand" }
            if isOrgSeat ? needsOnDemand : facts.isTeamByShape,
               let summary = await readSummary(),
               CursorUsageSummaryMapper.hasUsableSummaryPayload(summary) {
                CursorUsageSummaryMapper.appendMissingOnDemand(from: summary, to: &mapped.lines)
                mapped.plan = CursorUsageMapper.resolvedPlanLabel(
                    planInfoName: planName,
                    membershipType: CursorUsageMapper.membershipType(in: summary) ?? membership
                ) ?? mapped.plan
            }
        }

        if !isMerged, let grokBot = await optionalJSON("Grok Bot usage", { try await client.fetchGrokBotUsage(accessToken: accessToken) }),
           let line = CursorUsageMapper.mapGrokBotUsage(grokBot) {
            mapped.lines.append(line)
        }
        if planRead.value == nil { mapped.plan = mapped.plan ?? restoredPlan }
        return mapped
    }

    private func optionalJSON(_ label: String, _ request: () async throws -> HTTPResponse?) async -> [String: Any]? {
        let tag = LogTag.plugin("cursor")
        let response: HTTPResponse?
        do {
            response = try await request()
        } catch {
            AppLog.warn(tag, "\(signIn.account.cardID) optional \(label) request failed: \(error.localizedDescription)")
            return nil
        }
        guard let response else {
            AppLog.warn(tag, "\(signIn.account.cardID) optional \(label) request could not be prepared from the current session")
            return nil
        }
        guard response.isSuccess else {
            AppLog.warn(tag, "\(signIn.account.cardID) optional \(label) request returned HTTP \(response.statusCode)")
            return nil
        }
        guard let body = ProviderParse.jsonObject(response.body) else {
            AppLog.warn(tag, "\(signIn.account.cardID) optional \(label) response was not a JSON object")
            return nil
        }
        return body
    }
}
