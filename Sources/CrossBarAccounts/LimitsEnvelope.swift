import CrossBarMessages
import CrossBarSeats
import Foundation

package enum LimitsEnvelope {
    static let schema = "crossbar.limits.v2"

    struct Input: Sendable {
        var registry: CardRegistry
        var refreshInterval: TimeInterval
        var snapshots: [String: AccountSnapshot]
        /// By card id. An account without one is printed without the field.
        var accountKeys: [String: AccountKey] = [:]
        var generatedAt = Date()
    }

    static func encode(_ input: Input) -> Data {
        var providers: [String: WireProvider] = [:]
        for card in input.registry.cards {
            guard let snapshot = input.snapshots[card.id] else { continue }
            providers[card.id] = WireProvider(
                card: card,
                snapshot: snapshot,
                accountKey: input.accountKeys[card.id]?.rawValue,
                descriptors: input.registry.descriptors(for: card.id),
                refreshInterval: input.refreshInterval, generatedAt: input.generatedAt
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let envelope = WireEnvelope(
            schema: schema,
            generatedAt: CrossBarISO8601.string(from: input.generatedAt),
            providers: providers
        )
        return (try? encoder.encode(envelope))
            ?? Data(#"{"providers":{},"schema":"\#(schema)"}"#.utf8)
    }

    private struct WireEnvelope: Encodable {
        let schema: String
        let generatedAt: String
        let providers: [String: WireProvider]
    }

    private struct WireProvider: Encodable {
        /// The same for one account on every Mac, unlike the card id that keys this entry.
        let accountKey: String?
        let displayName: String
        let plan: String?
        let fetchedAt: String
        let expiresAt: String
        let stale: Bool
        let resources: [String: LimitResource]

        init(
            card: AccountCard, snapshot: AccountSnapshot, accountKey: String?, descriptors: [MetricDescriptor],
            refreshInterval: TimeInterval, generatedAt: Date
        ) {
            self.accountKey = accountKey
            displayName = card.fullName
            plan = snapshot.plan
            fetchedAt = CrossBarISO8601.string(from: snapshot.refreshedAt)
            let expiration = snapshot.staleAt(refreshInterval: refreshInterval)
            expiresAt = CrossBarISO8601.string(from: expiration)
            stale = generatedAt >= expiration

            resources = LimitsEnvelope.resources(of: snapshot, descriptors: descriptors)
        }
    }

    /// The limits and balances of one reading by name, which the phone page shows too.
    package static func resources(of snapshot: AccountSnapshot, descriptors: [MetricDescriptor]) -> [String: LimitResource] {
        var resources: [String: LimitResource] = [:]
        for descriptor in descriptors {
            guard let line = snapshot.line(label: descriptor.metricLabel) else { continue }
            for resource in descriptor.limitResources {
                if let value = LimitResource(resource: resource, line: line) { resources[resource.key] = value }
            }
        }
        return resources
    }

    /// What the app calls each of these resources, for the phone page. `crossbar limits` doesn't print it.
    package static func titles(of snapshot: AccountSnapshot, descriptors: [MetricDescriptor]) -> [String: String] {
        let resources = resources(of: snapshot, descriptors: descriptors)
        let titles = descriptors.flatMap { descriptor in
            descriptor.limitResources.map { ($0.key, snapshot.title(of: descriptor)) }
        }
        return Dictionary(titles, uniquingKeysWith: { first, _ in first }).filter { resources[$0.key] != nil }
    }
}

extension LimitResource {
    init?(resource: LimitResourceDescriptor, line: MetricLine) {
        self.init(kind: resource.kind.rawValue, unit: Self.progressUnit(line) ?? resource.unit)

        switch (resource.source, line) {
        case (.progress, .progress(_, let rawUsed, let rawLimit, _, let reset, let periodMs)),
             (.progressOrValue, .progress(_, let rawUsed, let rawLimit, _, let reset, let periodMs)):
            let boundedLimit = max(0, rawLimit)
            let boundedUsed = max(0, rawUsed)
            used = resource.kind == .consumption ? boundedUsed : nil
            available = resource.kind == .balance ? boundedLimit - boundedUsed : nil
            limit = boundedLimit
            remaining = max(0, boundedLimit - boundedUsed)
            utilization = boundedLimit > 0 ? boundedUsed / boundedLimit : nil
            resetsAt = reset.map(CrossBarISO8601.string(from:))
            windowSeconds = periodMs.map { Double($0) / 1_000 }

        case (.value, .values(_, let values, let expiries)),
             (.progressOrValue, .values(_, let values, let expiries)):
            guard let metric = resource.value(in: values) else { return nil }
            unit = metric.currencyCode?.lowercased() ?? unit
            if resource.kind == .balance {
                available = metric.number
            } else {
                used = metric.number
            }
            expiresAt = expiries.isEmpty ? nil : expiries.sorted().map(CrossBarISO8601.string(from:))

        default:
            return nil
        }
    }

    private static func progressUnit(_ line: MetricLine) -> String? {
        guard case .progress(_, _, _, let format, _, _) = line else { return nil }
        switch format {
        case .percent:
            return "percent"
        case .dollars:
            return "usd"
        case .currency(let code):
            return code.lowercased()
        case .count(let suffix):
            let unit = suffix.trimmed
            return unit.isEmpty ? nil : unit
        }
    }
}
