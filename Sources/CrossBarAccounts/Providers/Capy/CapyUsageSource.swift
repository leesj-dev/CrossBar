import Foundation

@MainActor
final class CapyUsageSource: UsageSource {
    private let signIn: AccountSignIn
    /// The organization the last balance read named, so a new account is named after it.
    private(set) var organization: String?

    init(signIn: AccountSignIn) {
        self.signIn = signIn
    }

    func read(_ credential: AccountCredential) async throws -> ProviderUsage {
        guard case .apiKey(let key) = credential else { throw ProviderError.signInExpired(.capy) }
        let usage = try await CapyUsageClient(http: signIn.http).balance(key: key)
        organization = usage.organization
        return CapyUsageMapper.map(usage)
    }
}

enum CapyUsageMapper {
    static func map(_ usage: CapyUsage) -> ProviderUsage {
        ProviderUsage(lines: [
            balance("Credits", usage.credits, format: .dollars),
            balance("Reviews", usage.reviewCredits, format: .count(suffix: "")),
            balance("Minutes", usage.machineMinutes, format: .count(suffix: ""))
        ].compactMap(\.self))
    }

    private static func balance(_ label: String, _ balance: CapyUsage.Balance?, format: ProgressFormat) -> MetricLine? {
        guard let balance else { return nil }
        if balance.unlimited { return .badge(label: label, text: "Unlimited") }
        guard let remaining = balance.remaining else { return nil }
        guard let granted = balance.granted, granted > 0, remaining <= granted else {
            return .values(label: label, values: [MetricValue(number: remaining, kind: format.metricKind, label: "left")])
        }
        return .progress(label: label, used: granted - remaining, limit: granted, format: format, resetsAt: balance.resetsAt)
    }
}
