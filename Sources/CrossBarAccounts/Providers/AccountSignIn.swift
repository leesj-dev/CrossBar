import Foundation

/// Whether sign-ins may be renewed now. None may while CrossBar quits, which would lose the new refresh token.
@MainActor
package final class TokenRenewals {
    package var areAllowed = true
}

/// One account's credential: read from its vault, renewed one grant at a time, and saved.
@MainActor
package final class AccountSignIn {
    package var account: Account
    private(set) var vault: any CredentialVault
    let http: any HTTPClient
    let now: () -> Date
    private let renewals: TokenRenewals
    /// One renewal at a time: a provider that rotates refresh tokens refuses a second renewal sent with
    /// the same one, so a caller that needs a renewal while one is in flight waits for its tokens, and a
    /// caller whose tokens another renewal already replaced takes the stored ones.
    private var renewal: Task<OAuthTokens, Error>?
    /// Tokens a renewal granted that the Keychain refused to save. The provider may already have spent
    /// the refresh token they replace, so they stand in for the stored credential until they are saved.
    private var unsavedRenewal: OAuthTokens?
    /// No renewal starts any more, but one that's underway is still saved.
    private(set) var renewalsStopped = false
    private var writesStopped = false
    /// The account was removed or has another sign-in now, while something with this one can still be under way.
    package var isRetired = false
    private var writesUnderway = 0
    /// Set while a new sign-in is proving itself, so nothing else's answer can stand in for its own.
    package var isCheckingNewSignIn = false
    private var credentialWrite: Task<Void, Error>?
    /// A token endpoint that rate-limited an early renewal is not asked again for an early one before this.
    private var earlyRenewalNotBefore = Date.distantPast
    /// One Keychain read at a time: a read that blocks, on a prompt nobody answers, holds a thread until
    /// it returns, so a later caller waits for that read instead of blocking another thread. A caller
    /// after a write waits for a read started before it to end, then reads again.
    private var credentialLoad: (task: Task<AccountCredential?, Error>, writes: Int)?
    private var credentialWrites = 0

    init(account: Account, vault: any CredentialVault, http: any HTTPClient, now: @escaping () -> Date, renewals: TokenRenewals) {
        self.account = account
        self.vault = vault
        self.http = http
        self.now = now
        self.renewals = renewals
    }

    package func loadCredential() async throws -> AccountCredential {
        if account.kind == .antigravity {
            guard let profile = account.antigravityProfile else { throw refusal(of: nil) }
            return .antigravity(profile)
        }
        if let unsavedRenewal {
            await saveRenewal(unsavedRenewal)
            return .oauth(unsavedRenewal)
        }
        while let stale = credentialLoad?.task, credentialLoad?.writes != credentialWrites {
            _ = try? await stale.value
            if credentialLoad?.task == stale { credentialLoad = nil }
        }
        let load = credentialLoad?.task ?? Task { try await loadOffMainActor { [vault, account] in try vault.load(account.id) } }
        credentialLoad = (load, credentialWrites)
        defer { if credentialLoad?.task == load { credentialLoad = nil } }
        guard let credential = try await load.value else { throw refusal(of: nil) }
        return credential
    }

    /// A refused sign-in has to be added again; a refused key or token can be replaced on the page. Without a
    /// credential, the way the account signs in decides.
    func refusal(of credential: AccountCredential?) -> ProviderError {
        let isKey = switch credential {
        case .apiKey: true
        case .oauth, .antigravity: false
        case nil: account.authMethod != .oauth
        }
        guard isKey else { return .signInExpired(account.kind) }
        return .keyRejected(account.organization == nil ? "\(account.kind.displayName) rejected the API key." : "GitHub rejected the token.")
    }

    /// Before each request that spends something.
    func requireAccount() throws {
        if isRetired { throw SignInIsChanging() }
    }

    func freshTokens(
        _ credential: AccountCredential,
        grant: @escaping @Sendable (String, any HTTPClient, Date) async throws -> OAuthGrant,
        renewWithin: TimeInterval = OAuthTokens.refreshMargin
    ) async throws -> OAuthTokens {
        guard case .oauth(let tokens) = credential else { throw ProviderError.invalidResponse }
        guard tokens.needsRefresh(at: now(), within: renewWithin), let expiresAt = tokens.expiresAt else { return tokens }
        guard !earlyRenewalIsHeld(expiresAt: expiresAt) else { return tokens }
        do {
            return try await renewedTokens(tokens, grant: grant)
        } catch let error where expiresAt > now() {
            holdEarlyRenewal(after: error)
            AppLog.warn(.auth, "\(account.cardID) early token renewal failed; keeping the current token: \(error.localizedDescription)")
            return tokens
        }
    }

    /// The usage read with the sign-in renewed once when the provider refuses the access token (401, or
    /// what `renewsOn` accepts): a token whose expiry the login never reported, or one the provider cut
    /// short, is renewed through the account's own refresh token and the read retried; a second refusal is
    /// the expired sign-in. No other answer renews.
    func authorizedRead(
        _ credential: AccountCredential,
        grant: @escaping @Sendable (String, any HTTPClient, Date) async throws -> OAuthGrant,
        renewWithin: TimeInterval = OAuthTokens.refreshMargin,
        renewsOn: (HTTPResponse) -> Bool = { $0.statusCode == 401 },
        read: (OAuthTokens) async throws -> HTTPResponse
    ) async throws -> (tokens: OAuthTokens, response: HTTPResponse) {
        var tokens = try await freshTokens(credential, grant: grant, renewWithin: renewWithin)
        var response = try await read(tokens)
        guard renewsOn(response), tokens.refreshToken != nil else { return (tokens, response) }
        AppLog.debug(.auth, "\(account.cardID) usage read unauthorized; renewing the sign-in once")
        tokens = try await renewedTokens(tokens, grant: grant)
        response = try await read(tokens)
        return (tokens, response)
    }

    private func renewedTokens(
        _ tokens: OAuthTokens,
        grant: @escaping @Sendable (String, any HTTPClient, Date) async throws -> OAuthGrant
    ) async throws -> OAuthTokens {
        guard !renewalsStopped, renewals.areAllowed else { throw SignInIsChanging() }
        if let renewal { return try await renewal.value }
        guard let refreshToken = tokens.refreshToken else { return tokens }
        let renewal = Task {
            defer { self.renewal = nil }
            var tokens = tokens
            if case .oauth(let stored)? = try? await loadCredential() {
                guard stored.accessToken == tokens.accessToken else { return stored }
                // Its identity can have been added since the caller read it.
                tokens.extras = stored.extras
            }
            let granted = try await grant(refreshToken, http, now())
            tokens.accessToken = granted.accessToken
            if let refresh = granted.refreshToken { tokens.refreshToken = refresh }
            tokens.expiresAt = granted.expiresAt
            await saveRenewal(tokens)
            return tokens
        }
        self.renewal = renewal
        return try await renewal.value
    }

    func replaceCredential(_ credential: AccountCredential) async throws {
        guard !writesStopped else { return }
        try await write { try $0.update(credential, for: $1) }
        if case .oauth(let saved) = credential, saved.accessToken == unsavedRenewal?.accessToken { unsavedRenewal = nil }
    }

    /// Adds the identity a sign-in lacks. A renewal or another sign-in saved since the stored one was read stays as it is.
    func addIdentity(_ identity: String) async throws {
        guard case .oauth(let read) = try await loadCredential() else { return }
        var identified = read
        identified.extras[OAuthTokens.identityKey] = identity
        try await write(unlessStopping: true) { [identified] vault, id in
            if try vault.load(id) == .oauth(read) { try vault.update(.oauth(identified), for: id) }
        }
    }

    /// Writes run one at a time, so `stopRenewals` can wait out whichever is underway. With `unlessStopping`, one that
    /// `stopRenewals` finds still waiting for its turn is left out.
    private func write(
        unlessStopping: Bool = false, _ change: @escaping @Sendable (any CredentialVault, UUID) throws -> Void
    ) async throws {
        let previous = credentialWrite
        writesUnderway += 1
        let write = Task { [vault, account] in
            defer { writesUnderway -= 1 }
            _ = await previous?.result
            if unlessStopping, renewalsStopped { return }
            try await loadOffMainActor { try change(vault, account.id) }
        }
        credentialWrite = write
        try await write.value
        credentialWrites += 1
    }

    private func earlyRenewalIsHeld(expiresAt: Date) -> Bool {
        expiresAt > now() && now() < earlyRenewalNotBefore
    }

    private func holdEarlyRenewal(after error: Error) {
        guard case ProviderError.rateLimited(let retryAfter?) = error else { return }
        earlyRenewalNotBefore = now().addingTimeInterval(retryAfter)
    }

    /// Lets a renewal or write that's underway finish and be saved, and saves nothing after it, so neither can overwrite
    /// the sign-in replacing this one. `resumeRenewals` undoes it if the replacement doesn't go through.
    package func stopRenewals(timeout: TimeInterval = RefreshDeadline.defaultTimeout) async throws {
        guard !renewalsStopped else { throw SignInIsChanging() }
        renewalsStopped = true
        // Only the waiter times out. Cancelling the grant could lose a rotated refresh token.
        if renewal != nil || writesUnderway > 0 {
            _ = await RefreshDeadline.run(timeout: timeout) { [self] in
                _ = await renewal?.result
                while writesUnderway > 0 { _ = await credentialWrite?.result }
                return true
            }
        }
        writesStopped = renewal == nil && writesUnderway == 0
        guard writesStopped else {
            await resumeRenewals(timeout: 0)
            throw ProviderError.unavailable("The sign-in is still refreshing. Try again.")
        }
    }

    /// Whether nothing would be lost if CrossBar quit now.
    package var isSaved: Bool { renewal == nil && writesUnderway == 0 && unsavedRenewal == nil }

    /// Waits for a renewal or write that's underway, and until `end` keeps trying to save one that the Keychain refused.
    package func finishSaving(until end: ContinuousClock.Instant) async {
        _ = await renewal?.result
        while writesUnderway > 0 { _ = await credentialWrite?.result }
        while let unsavedRenewal, !isRetired {
            await saveRenewal(unsavedRenewal)
            guard self.unsavedRenewal != nil, ContinuousClock.now < end else { return }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    /// Moves a new sign-in that proved itself onto the store that now holds it.
    package func adopt(_ vault: any CredentialVault) {
        self.vault = vault
        isCheckingNewSignIn = false
    }

    package func resumeRenewals(timeout: TimeInterval = RefreshDeadline.defaultTimeout) async {
        (renewalsStopped, writesStopped) = (false, false)
        guard unsavedRenewal != nil else { return }
        _ = await RefreshDeadline.run(timeout: timeout) { [self] in
            if let unsavedRenewal { await saveRenewal(unsavedRenewal) }
        }
    }

    func saveRenewal(_ tokens: OAuthTokens) async {
        unsavedRenewal = tokens
        do {
            try await replaceCredential(.oauth(tokens))
        } catch {
            AppLog.error(.auth, "\(account.cardID) couldn't save the renewed sign-in; keeping it and retrying: \(error.localizedDescription)")
        }
    }
}
