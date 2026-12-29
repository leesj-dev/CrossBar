import Foundation

/// One account's sign-in and the source its usage is read from.
@MainActor
package final class AccountRuntime: LimitsReading {
    package let signIn: AccountSignIn
    package let source: any UsageSource

    package var account: Account { signIn.account }
    var card: AccountCard { AccountCard(account: account) }

    init(signIn: AccountSignIn, source: any UsageSource) {
        self.signIn = signIn
        self.source = source
    }

    /// The account's resets, one item each, and the claim that spends the chosen one. `expiries` are the
    /// resets row's own, which list ChatGPT's credits.
    package func resetClaimService(
        expiries: [Date] = [],
        refreshAccount: @escaping @MainActor () async -> RefreshOutcome
    ) -> ResetClaimService? {
        guard let source = source as? any ResetClaiming else { return nil }
        return ResetClaimService(
            accountID: account.cardID, items: source.resetItems(shownExpiries: expiries),
            claimReset: { await source.claim($0, requestID: $1) }, refreshAccount: refreshAccount
        )
    }

    package func forgetHourlyReads() {
        (source as? any HourlyReading)?.forgetHourlyReads()
    }

    package func restore(_ snapshot: AccountSnapshot) {
        (source as? any SnapshotRestoring)?.restore(snapshot)
    }

    package func refreshHourlyReads(of snapshot: AccountSnapshot) async -> AccountSnapshot? {
        await (source as? any HourlyRefreshing)?.refreshHourlyReads(of: snapshot)
    }

    package func refresh() async -> Result<AccountSnapshot, RefreshFailure> {
        do {
            return .success(try await readSnapshot(using: signIn.loadCredential()))
        } catch ProviderError.keyRejected(let message) {
            // Only here is there an account, with a page to replace its key on.
            return .failure(RefreshFailure(message: "\(message) Replace it on the account's page.", kind: .refused))
        } catch {
            return .failure(RefreshFailure(error: error))
        }
    }

    @discardableResult
    package func readSnapshot(using credential: AccountCredential) async throws -> AccountSnapshot {
        let usage: ProviderUsage
        do {
            usage = try await source.read(credential)
        } catch ProviderError.signInExpired {
            throw signIn.refusal(of: credential)
        }
        var snapshot = AccountSnapshot(card: card, plan: usage.plan, lines: usage.lines, notice: usage.notice)
        if case .antigravity(let profile) = credential { snapshot.antigravityProfileID = profile.id }
        snapshot.lineTitles = usage.lineTitles.isEmpty ? nil : usage.lineTitles
        snapshot.resetGrants = usage.resetGrants
        if account.kind == .claude || account.kind == .codex { snapshot.signInIdentity = credential.signInIdentity }
        return snapshot
    }
}
