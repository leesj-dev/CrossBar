import Foundation

@MainActor
final class OllamaUsageSource: SnapshotRestoring, HourlyReading {
    private let signIn: AccountSignIn
    private var accountRead = SecondaryRead<Data>()
    /// The plan last saved, shown until a plan read of this launch has answered.
    private var restoredPlan: String?

    init(signIn: AccountSignIn) {
        self.signIn = signIn
    }

    /// The address the last account read reported.
    var email: String? { accountRead.value.flatMap(OllamaUsageMapper.email(from:)) }

    func read(_ credential: AccountCredential) async throws -> ProviderUsage {
        guard case .apiKey(let key) = credential else { throw ProviderError.invalidResponse }
        let client = OllamaUsageClient(http: signIn.http)
        let balance = try await client.fetchBalance(apiKey: key)
        try ProviderError.requireSuccess(balance, kind: .ollama)
        if accountRead.isDue(at: signIn.now()) {
            accountRead.record((try? await client.fetchAccount(apiKey: key))?.statedBody, at: signIn.now())
        }
        var usage = try OllamaUsageMapper.map(balanceBody: balance.body, accountBody: accountRead.value)
        if accountRead.value == nil { usage.plan = restoredPlan }
        return usage
    }

    func restore(_ snapshot: AccountSnapshot) {
        restoredPlan = snapshot.plan
    }

    func forgetHourlyReads() {
        accountRead.forget()
    }
}
