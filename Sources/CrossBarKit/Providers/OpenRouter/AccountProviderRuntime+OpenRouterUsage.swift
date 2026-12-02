import Foundation

extension AccountProviderRuntime {
    func refreshOpenRouter(_ credential: AccountCredential) async throws -> ProviderUsage {
        guard case .apiKey(let apiKey) = credential else { throw ProviderError.invalidResponse }
        let client = OpenRouterUsageClient(http: http)
        let key = try await client.key(apiKey: apiKey, now: now())
        switch key.kind {
        case .standard:
            return ProviderUsage(plan: key.plan, lines: key.lines)
        case .management:
            let credits = try await client.creditsLines(apiKey: apiKey)
            return ProviderUsage(plan: key.plan, lines: credits + key.lines)
        }
    }
}
