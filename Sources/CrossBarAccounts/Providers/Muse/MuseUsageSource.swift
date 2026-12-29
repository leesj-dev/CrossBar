import Foundation

@MainActor
final class MuseUsageSource: SnapshotRestoring {
    private let signIn: AccountSignIn
    private var lastKnown: [MetricLine] = []

    init(signIn: AccountSignIn) {
        self.signIn = signIn
    }

    func read(_ credential: AccountCredential) async throws -> ProviderUsage {
        guard case .oauth(let tokens) = credential else { throw ProviderError.invalidResponse }
        let account = try await MuseUsageClient(http: signIn.http).account(token: tokens.accessToken)
        let usage = try MuseUsageMapper.map(account, lastKnown: lastKnown, now: signIn.now())
        lastKnown = usage.lines
        return usage
    }

    func restore(_ snapshot: AccountSnapshot) {
        lastKnown = snapshot.lines
    }
}
