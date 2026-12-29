import Foundation

@MainActor
final class ClaudeUsageSource: SnapshotRestoring, HourlyReading, HourlyRefreshing, ResetClaiming {
    private let signIn: AccountSignIn
    private let sessions: ClaudeSessions
    /// The session of the credential last read with.
    private(set) var lastSession: ClaudeSession?
    private var forcedReadsPending = false
    private var restoredPlan: String?
    private var restoredResets: MetricLine?
    private var restoredGrants: ClaudeResetGrantStatus?

    init(signIn: AccountSignIn, sessions: ClaudeSessions) {
        self.signIn = signIn
        self.sessions = sessions
    }

    /// One usage read per pass, shared with any other card on the same login and never sent inside its
    /// 429 window. The profile and the reset grants are read in the secondary-reads slot instead, apart
    /// from it: Anthropic answers a grants read sent right after a usage read with a 429.
    func read(_ credential: AccountCredential) async throws -> ProviderUsage {
        let session = openSession(for: credential)
        let forced = forcedReadsPending
        forcedReadsPending = false
        if let wait = session.wait(at: signIn.now()) { throw ProviderError.rateLimited(retryAfter: wait) }
        let client = ClaudeUsageClient(httpClient: signIn.http)
        let (tokens, response) = try await signIn.authorizedRead(credential, grant: ClaudeLogin.refresh) { tokens in
            let request: @MainActor () async throws -> HTTPResponse = { try await client.fetchUsage(accessToken: tokens.accessToken) }
            // Cards on one login share a request to save its budget, but a new sign-in must prove itself.
            return try await signIn.isCheckingNewSignIn ? session.send(at: signIn.now(), request) : session.usage(at: signIn.now(), request)
        }
        var lines = try ClaudeUsageMapper.mapUsageResponse(response)
        let grantsAge = forced ? RefreshSetting.forcedResetGrantsMinimumAge : RefreshSetting.secondaryReadInterval
        if session.resetGrants.isOlder(than: grantsAge, at: signIn.now()) {
            try? await readResetGrants(session, accessToken: tokens.accessToken)
        }
        if session.wait(at: signIn.now()) == nil, forced {
            try? await readProfile(session, tokens: tokens)
        }
        if let resets = resetsLine(session) { lines.append(resets) }
        let plan = session.planRead.value
        return ProviderUsage(
            plan: plan, lines: lines, lineTitles: ClaudeUsageMapper.lineTitles(plan: plan), resetGrants: resetGrants(session)
        )
    }

    func restore(_ snapshot: AccountSnapshot) {
        restoredPlan = snapshot.plan
        restoredResets = snapshot.line(label: ClaudeResetGrantStatus.lineLabel)
        restoredGrants = snapshot.resetGrants
    }

    func forgetHourlyReads() {
        forcedReadsPending = true
    }

    func resetItems(shownExpiries: [Date]) -> [ResetItem] {
        resetGrants(lastSession)?.items(now: signIn.now()) ?? []
    }

    func claim(_ reset: ResetClaimRef, requestID: String) async -> ResetClaimOutcome {
        guard case .claudeGrant(let id) = reset else { return .failed(.refused) }
        return await claimGrant(id, redeemRequestID: requestID)
    }

    /// Reads the plan once an hour, apart from the usage read. Every reason a due read doesn't go out is
    /// logged, so a plan that never arrives can be traced.
    func refreshHourlyReads(of snapshot: AccountSnapshot) async -> AccountSnapshot? {
        let tag = LogTag.plugin("claude")
        let launched = lastSession == nil ? try? await signIn.loadCredential() : nil
        guard let session = lastSession ?? launched.map({ openSession(for: $0) }) else {
            AppLog.notice(tag, "\(signIn.account.cardID) hourly plan read skipped: no stored sign-in")
            return nil
        }
        guard session.planRead.isDue(at: signIn.now()) else { return nil }
        if let wait = session.wait(at: signIn.now()) {
            AppLog.notice(tag, "\(signIn.account.cardID) hourly plan read skipped: Claude asked to wait \(Int(wait))s")
            return nil
        }
        let tokens: OAuthTokens
        do {
            tokens = try await signIn.freshTokens(try await signIn.loadCredential(), grant: ClaudeLogin.refresh)
        } catch {
            AppLog.notice(tag, "\(signIn.account.cardID) hourly plan read skipped: \(error.localizedDescription)")
            return nil
        }
        try? await readProfile(session, tokens: tokens)
        var updated = snapshot
        updated.plan = session.planRead.value
        let titles = ClaudeUsageMapper.lineTitles(plan: updated.plan)
        updated.lineTitles = titles.isEmpty ? nil : titles
        return updated == snapshot ? nil : updated
    }

    private func readProfile(_ session: ClaudeSession, tokens: OAuthTokens) async throws {
        do {
            let client = ClaudeUsageClient(httpClient: signIn.http)
            let response = try await session.send(at: signIn.now()) { try await client.fetchProfile(accessToken: tokens.accessToken) }
            if ProviderError.isAuthFailure(response) { throw ProviderError.signInExpired(.claude) }
            let profile = try ClaudeUsageClient.decodeProfile(response)
            if tokens.extras[OAuthTokens.identityKey] == nil {
                try? await signIn.addIdentity(profile.identity)
                sessions.rekey(session, to: profile.identity)
            }
            if let uuid = profile.organization?.uuid, UUID(uuidString: uuid) != nil { session.organizationUUID = uuid }
            session.planRead.record(ClaudeUsageMapper.formatLivePlan(profile: profile), at: signIn.now())
        } catch {
            guard !Task.isCancelled else { throw error }
            AppLog.warn(LogTag.plugin("claude"), "plan lookup failed; retrying in an hour: \(error.localizedDescription)")
            session.planRead.record(nil, at: signIn.now())
            throw error
        }
    }

    private func openSession(for credential: AccountCredential) -> ClaudeSession {
        let session = sessions.session(for: credential.identity ?? "card:\(signIn.account.cardID)")
        if session.planRead.value == nil, let plan = restoredPlan {
            session.planRead.record(plan, at: signIn.now())
            session.planRead.forget()
        }
        lastSession = session
        return session
    }

    private func resetsLine(_ session: ClaudeSession) -> MetricLine? {
        guard let check = session.resetGrants.check else { return restoredResets }
        return check.status?.line(now: signIn.now())
    }

    /// The login's last grants answer, or the saved one until this launch reads its own.
    private func resetGrants(_ session: ClaudeSession?) -> ClaudeResetGrantStatus? {
        guard let check = session?.resetGrants.check else { return restoredGrants }
        return check.status
    }

    /// Reads the login's reset grants, or waits for the read already underway. A failure only costs the row,
    /// never the bars. A read that can't connect before the first answer, such as a Mac waking with no
    /// network, stays due for the next pass.
    private func readResetGrants(_ session: ClaudeSession, accessToken: String) async throws {
        if let reading = session.resetGrants.reading { return try await reading.value }
        let reading = Task { try await self.checkResetGrants(session, accessToken: accessToken) }
        session.resetGrants.reading = reading
        defer { session.resetGrants.reading = nil }
        try await reading.value
    }

    private func checkResetGrants(_ session: ClaudeSession, accessToken: String) async throws {
        let tag = LogTag.plugin("claude")
        let now = signIn.now()
        let answered = session.resetGrants.check != nil
        let epoch = session.resetGrants.claimEpoch
        do {
            let client = ClaudeUsageClient(httpClient: signIn.http)
            let response = try await session.send(at: now) { try await client.fetchResetGrants(accessToken: accessToken) }
            let status = try ClaudeUsageMapper.mapResetGrantStatus(response)
            if session.resetGrants.claimEpoch == epoch {
                session.resetGrants.check = ClaudeResetGrantsCheck(status: status)
                session.resetGrants.askedAt = now
            }
            let grants = status?.availableGrants(now: now) ?? []
            AppLog.notice(
                tag,
                """
                \(signIn.account.cardID) reset grants read: \(grants.count) grants, \
                \(grants.reduce(0) { $0 + $1.resetsLeft }) resets left, \(grants.count(where: \.usableNow)) usable now
                """
            )
        } catch {
            guard !Task.isCancelled, session.resetGrants.claimEpoch == epoch else { throw error }
            let offlineBeforeAnswer = !answered && ResetClaimFailure(error) == .connection
            AppLog.warn(
                tag,
                """
                \(signIn.account.cardID) reset grants lookup failed; \
                retrying \(offlineBeforeAnswer ? "on the next pass" : "in an hour"): \(error.localizedDescription)
                """
            )
            if !offlineBeforeAnswer { session.resetGrants.askedAt = now }
            throw error
        }
    }

    /// Spends a reset from the grant on the row the user chose, as Claude Code does, not Anthropic's
    /// next grant.
    private func claimGrant(_ grantID: String, redeemRequestID: String) async -> ResetClaimOutcome {
        let tag = LogTag.plugin("claude")
        let cardID = signIn.account.cardID
        let session: ClaudeSession
        let tokens: OAuthTokens
        do {
            let credential = try await signIn.loadCredential()
            session = lastSession ?? openSession(for: credential)
            tokens = try await signIn.freshTokens(credential, grant: ClaudeLogin.refresh)
            // A reset listed from the saved answer is checked against a fresh one before anything is spent.
            if session.resetGrants.check == nil { try await readResetGrants(session, accessToken: tokens.accessToken) }
        } catch {
            AppLog.error(tag, "\(cardID) reset claim: couldn't prepare the claim: \(error.localizedDescription)")
            return .failed(ResetClaimFailure(error))
        }
        guard let status = session.resetGrants.check?.status, let chosen = status.claimableGrant(grantID) else {
            AppLog.warn(tag, "\(cardID) reset claim: the chosen grant has no reset left in the last reset-grants check")
            return .noCredit
        }
        guard Self.matches(grantID, Self.grantIDPattern), Self.matches(redeemRequestID, Self.requestIDPattern) else {
            AppLog.error(tag, "\(cardID) reset claim: refusing a malformed grant id or request id")
            return .failed(.refused)
        }

        let organizationUUID: String
        do {
            if session.organizationUUID == nil { try await readProfile(session, tokens: tokens) }
            guard let uuid = session.organizationUUID else { throw ProviderError.invalidResponse }
            organizationUUID = uuid
        } catch {
            AppLog.error(tag, "\(cardID) reset claim: couldn't prepare the claim: \(error.localizedDescription)")
            return .failed(ResetClaimFailure(error))
        }

        // A claim whose answer never arrived may have landed. Retrying it under its original request id
        // lets Anthropic answer `already_used` instead of spending another reset from the same grant.
        // The profile can only now have shown whose claims these are.
        let requestID = session.unsettledClaims[grantID] ?? redeemRequestID
        let response: HTTPResponse
        do {
            response = try await signIn.authorizedRead(.oauth(tokens), grant: ClaudeLogin.refresh) { tokens in
                try signIn.requireAccount()
                return try await ClaudeUsageClient(httpClient: signIn.http).claimResetGrant(
                    accessToken: tokens.accessToken, organizationUUID: organizationUUID,
                    grantID: grantID, requestID: requestID
                )
            }.response
        } catch {
            AppLog.error(tag, "\(cardID) reset claim: request failed: \(error.localizedDescription)")
            session.unsettledClaims[grantID] = requestID
            return .failed(ResetClaimFailure(error))
        }
        let body = response.isSuccess ? ProviderParse.jsonObject(response.body) : nil
        let next = status.nextGrantID.flatMap { id in status.grants.first { $0.id == id } }?.kind
        // A renewable sign-in was already renewed and retried, so a 401 that survives is a scope refusal.
        let outcome: ResetClaimOutcome = response.statusCode == 401 && tokens.refreshToken != nil
            ? .failed(.notPermitted)
            : ClaudeUsageMapper.resetClaimOutcome(from: response, next: next == chosen.kind ? nil : next)
        outcome.log(tag, cardID: cardID, response: response)
        // An answer that CrossBar doesn't know says nothing about whether the reset was spent.
        let isAnswered = body?["result"] is String && outcome != .failed(.refused)
        if outcome == .unconfirmed || (response.isSuccess && !isAnswered) || response.statusCode >= 500 {
            session.unsettledClaims[grantID] = requestID
        } else if isAnswered {
            session.unsettledClaims[grantID] = nil
        }
        switch outcome {
        case .success, .unconfirmed, .noCredit, .notNextReset:
            let resetsLeft = ProviderParse.number(body?["resets_left"]).flatMap { ProviderParse.int($0.rounded(.down)) }
            session.resetGrants.settleClaim(grantID: grantID, outcome: outcome, resetsLeft: resetsLeft, at: signIn.now())
        case .nothingToReset, .unavailableNow, .failed:
            break
        }
        return outcome
    }

    private static let grantIDPattern = "^[a-z0-9_-]{1,40}$"
    private static let requestIDPattern = "^[A-Za-z0-9_-]{1,64}$"

    private static func matches(_ value: String, _ pattern: String) -> Bool {
        value.range(of: pattern, options: .regularExpression) != nil
    }
}
