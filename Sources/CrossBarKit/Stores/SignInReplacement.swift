import CrossBarAccounts
import Foundation

/// Gives an account a new sign-in. The account keeps its name and its place, and nothing changes unless the new sign-in
/// belongs to it and its usage can be read with it.
@MainActor
struct SignInReplacement {
    let accounts: AccountStore
    let limitsStore: LimitsStore
    let catalog: ProviderCatalog
    /// What has to happen once an account has another sign-in.
    let didReplace: @MainActor (Account) -> Void

    /// Saves a pasted key only once the account's usage read accepts it and the account is still added,
    /// so a refused key never replaces one that works and a removed account's key never comes back.
    func replaceKey(_ key: String, for cardID: String) async throws {
        try await replace(with: .apiKey(key.trimmed), for: cardID)
    }

    func replace(with credential: AccountCredential, for cardID: String) async throws {
        guard let runtime = limitsStore.runtime(for: cardID) else { return }
        let account = runtime.account
        try await requireSameAccount(credential, as: account)
        try await accounts.checkForDuplicate(credential, kind: account.kind, organization: account.organization, excluding: account.id)
        // The new sign-in reads into its own runtime and vault: the previous sign-in's history and plan
        // can't be reused, and a refused token can't fall back on the stored one.
        let provisional = ProvisionalCredentialVault(credential)
        let replacement = catalog.runtime(for: account, vault: provisional)
        replacement.signIn.isCheckingNewSignIn = true
        let snapshot = try await replacement.readSnapshot(using: credential)
        try Task.checkCancellation()
        try await runtime.signIn.stopRenewals()
        do {
            try Task.checkCancellation()
            guard let current = limitsStore.runtime(for: cardID) else { return }
            guard current === runtime else {
                throw ProviderError.unavailable("This account’s sign-in changed while CrossBar was checking it. Try again.")
            }
            guard (runtime.source as? CodexUsageSource)?.isClaiming != true else {
                throw ProviderError.unavailable("A reset is still in progress. Try again.")
            }
            // The account's identity can have become known during the read. Nothing writes to its sign-in now.
            try await requireSameAccount(credential, as: account)
            // A read can renew the sign-in, so what's saved is what the read ended on.
            try await accounts.replaceCredential(provisional.load(account.id) ?? credential, for: account.id)
            // The account can have been removed before the save had its turn.
            guard limitsStore.runtime(for: cardID) === runtime else { return }
            replacement.signIn.adopt(accounts.credentialVault)
            replacement.signIn.account = runtime.account // The account may have been renamed during the read.
            limitsStore.replaceRuntime(replacement, snapshot: snapshot)
            didReplace(runtime.account)
        } catch {
            await runtime.signIn.resumeRenewals()
            throw error
        }
    }

    private func requireSameAccount(_ credential: AccountCredential, as account: Account) async throws {
        guard credential.namesAnAccount else { return }
        let saved: AccountCredential?
        do {
            saved = try await accounts.credential(for: account.id)
        } catch is DecodingError {
            // Signing in again can repair an unreadable credential.
            return
        } catch {
            throw ProviderError.unavailable("CrossBar couldn't check the saved sign-in for \(account.label). Check Keychain access and try again.")
        }
        if let saved, credential.isOfAnotherAccount(than: saved) {
            throw ProviderError.unavailable("That's a different account. Sign in to this one, or use Add New Account.")
        }
    }
}
