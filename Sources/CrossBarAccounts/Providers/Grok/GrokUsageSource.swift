import Foundation

@MainActor
final class GrokUsageSource: SnapshotRestoring, HourlyReading {
    private let signIn: AccountSignIn
    private var planRead = SecondaryRead<String>()

    init(signIn: AccountSignIn) {
        self.signIn = signIn
    }

    func read(_ credential: AccountCredential) async throws -> ProviderUsage {
        let client = GrokUsageClient(httpClient: signIn.http)
        let (tokens, usage) = try await signIn.authorizedRead(credential, grant: GrokLogin.refresh) { tokens in
            try await client.fetchCreditsConfig(accessToken: tokens.accessToken)
        }
        let mapped = try GrokUsageMapper.mapCreditsConfig(usage)
        if planRead.isDue(at: signIn.now()) {
            let settings = try? await client.fetchSettings(accessToken: tokens.accessToken)
            planRead.record(settings.flatMap(GrokUsageMapper.planName(from:)), at: signIn.now())
        }
        return ProviderUsage(plan: planRead.value, lines: mapped.lines, notice: mapped.notice)
    }

    func restore(_ snapshot: AccountSnapshot) {
        guard let plan = snapshot.plan else { return }
        planRead.record(plan, at: signIn.now())
        planRead.forget()
    }

    func forgetHourlyReads() {
        planRead.forget()
    }
}
