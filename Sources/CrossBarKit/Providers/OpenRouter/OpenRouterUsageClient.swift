import Foundation

struct OpenRouterUsageClient: Sendable {
    static let creditsURL = "https://openrouter.ai/api/v1/credits"
    static let keyURL = "https://openrouter.ai/api/v1/key"

    var http: any HTTPClient

    func key(apiKey: String, now: Date) async throws -> OpenRouterKey {
        try OpenRouterUsageMapper.key(try await get(Self.keyURL, apiKey: apiKey), now: now)
    }

    /// Empty for a Management key scoped to one workspace: OpenRouter bills credits per account and
    /// refuses such a key the account's credits with a 403.
    func creditsLines(apiKey: String) async throws -> [MetricLine] {
        let response = try await send(Self.creditsURL, apiKey: apiKey)
        if response.statusCode == 403 { return [] }
        try ProviderError.requireSuccess(response, kind: .openrouter)
        return try OpenRouterUsageMapper.creditsLines(response.body)
    }

    private func get(_ urlString: String, apiKey: String) async throws -> Data {
        let response = try await send(urlString, apiKey: apiKey)
        try ProviderError.requireSuccess(response, kind: .openrouter)
        return response.body
    }

    private func send(_ urlString: String, apiKey: String) async throws -> HTTPResponse {
        guard let url = URL(string: urlString) else {
            throw ProviderError.invalidResponse
        }
        return try await LoginHTTP.get(url, bearerToken: apiKey, using: http, headers: ["Accept": "application/json"])
    }
}
