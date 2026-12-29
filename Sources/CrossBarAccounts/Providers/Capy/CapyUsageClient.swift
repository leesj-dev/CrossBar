import Foundation

/// The balances Capy's public usage API reports for an organization.
struct CapyUsage: Hashable, Sendable {
    struct Balance: Hashable, Sendable {
        var remaining: Double?
        var granted: Double?
        var resetsAt: Date?
        var unlimited = false
    }

    var organization: String?
    var credits: Balance?
    var reviewCredits: Balance?
    var machineMinutes: Balance?
}

/// Reads an organization's balances through Capy's public API with a read-only key.
struct CapyUsageClient: Sendable {
    static let balanceURL = URL(string: "https://api.capy.ai/api/v1/usage/balance")!
    var http: any HTTPClient
    var retryDelay: Duration = .seconds(1)

    private struct BalanceBody: Decodable {
        struct Organization: Decodable { var name: String? }
        struct Allowance: Decodable {
            var feature: String
            var unit: String?
            var granted: Double?
            var remaining: Double?
            var resetsAt: String?
        }

        var organization: Organization?
        var grantedDollars: Double?
        var remainingDollars: Double?
        var resetsAt: String?
        var unlimited: Bool
        var included: [Allowance]?
    }

    /// Capy's usage analytics answer 503 now and then while they sync, so a read tries twice more before failing.
    func balance(key: String) async throws -> CapyUsage {
        var response = try await get(key: key)
        for _ in 0..<2 where response.statusCode == 503 {
            try await Task.sleep(for: retryDelay)
            response = try await get(key: key)
        }
        if response.statusCode == 403 {
            throw ProviderError.unavailable("Capy didn’t allow this key to read the organization’s usage. Use a key with access to the whole organization.")
        }
        if response.statusCode == 401 { throw ProviderError.keyRejected("Capy rejected the API key.") }
        try ProviderError.requireSuccess(response, kind: .capy)
        return try Self.usage(fromBalance: response.body)
    }

    static func usage(fromBalance data: Data) throws -> CapyUsage {
        let body: BalanceBody
        do {
            body = try JSONDecoder().decode(BalanceBody.self, from: data)
        } catch is DecodingError {
            throw ProviderError.invalidResponse
        }
        var usage = CapyUsage(organization: body.organization?.name?.nilIfEmpty)
        usage.credits = .init(
            remaining: body.remainingDollars, granted: body.grantedDollars, resetsAt: try date(body.resetsAt), unlimited: body.unlimited
        )
        let features = body.included?.map(\.feature) ?? []
        guard Set(features).count == features.count else { throw ProviderError.invalidResponse }
        for allowance in body.included ?? [] {
            let balance = CapyUsage.Balance(remaining: allowance.remaining, granted: allowance.granted, resetsAt: try date(allowance.resetsAt))
            switch (allowance.feature, allowance.unit?.lowercased()) {
            case ("review_credits", "credits"): usage.reviewCredits = balance
            case ("machine_minutes", "minutes"): usage.machineMinutes = balance
            default: continue
            }
        }
        return usage
    }

    private static func date(_ text: String?) throws -> Date? {
        guard let text else { return nil }
        guard let date = CrossBarISO8601.date(from: text) else { throw ProviderError.invalidResponse }
        return date
    }

    private func get(key: String) async throws -> HTTPResponse {
        try await LoginHTTP.get(Self.balanceURL, bearerToken: key.trimmed, using: http, headers: ["Accept": "application/json"])
    }
}
