import Foundation

package struct AntigravityUsageSource: UsageSource {
    package typealias Usage = @Sendable (_ profile: UUID) async throws -> Data

    let usage: Usage

    package func read(_ credential: AccountCredential) async throws -> ProviderUsage {
        guard case .antigravity(let profile) = credential else { throw ProviderError.signInExpired(.antigravity) }
        try Task.checkCancellation()
        return try await AntigravityUsageMapper.map(usage(profile.id))
    }
}
