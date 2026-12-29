import Foundation

package struct AccountSnapshot: Hashable, Sendable, Codable {
    let cardID: String
    package let displayName: String
    var antigravityProfileID: UUID?
    package var plan: String?
    var lines: [MetricLine]
    /// Row titles this reading renames, keyed by line label. Older snapshots carry none.
    var lineTitles: [String: String]?
    /// Claude's last reset-grants answer, so each reset keeps its kind and Use at launch. Older snapshots
    /// carry none.
    var resetGrants: ClaudeResetGrantStatus?
    package var notice: String?
    /// The Claude or ChatGPT account the reading's sign-in belongs to, which
    /// `AccountKeyStore` makes the account's key from. Other providers and older
    /// snapshots carry none.
    package var signInIdentity: String?
    package var refreshedAt: Date

    private enum CodingKeys: String, CodingKey {
        case cardID = "providerID"
        case displayName, antigravityProfileID, plan, lines, lineTitles, resetGrants, notice, signInIdentity, refreshedAt
    }

    init(
        cardID: String,
        displayName: String,
        plan: String? = nil,
        lines: [MetricLine],
        notice: String? = nil,
        refreshedAt: Date = Date()
    ) {
        self.cardID = cardID
        self.displayName = displayName
        self.plan = plan
        self.lines = lines
        self.notice = notice
        self.refreshedAt = refreshedAt
    }

    package func line(label: String) -> MetricLine? {
        lines.first { $0.label == label }
    }

    /// The row's title in this reading.
    package func title(of descriptor: MetricDescriptor) -> String {
        lineTitles?[descriptor.metricLabel] ?? descriptor.title
    }

    /// The row of `descriptor` as this reading has it.
    package func data(for descriptor: MetricDescriptor) -> MetricReading? {
        guard let line = line(label: descriptor.metricLabel) else { return nil }
        let title = title(of: descriptor)
        var data = descriptor.sample
        data.title = title
        switch line {
        case .progress(_, let used, let limit, let format, let resetsAt, let periodDurationMs):
            let normalizedUsed = format == .percent ? ProviderParse.clampPercent(used) : used
            var result = MetricReading(
                title: title,
                kind: format.metricKind,
                currencyCode: format.currencyCode,
                used: normalizedUsed,
                limit: limit,
                resetsAt: resetsAt,
                periodDurationMs: periodDurationMs
            )
            result.sessionStartSignal = descriptor.sample.sessionStartSignal
            result.isGrantedBalance = descriptor.sample.isGrantedBalance
            return result
        case .values(_, let values, let expiriesAt):
            data.values = values
            data.limit = nil
            data.expiriesAt = expiriesAt
            data.hasData = !data.values.isEmpty
            return data
        case .badge(_, let text):
            data.valueTextOverride = text
            return data
        }
    }

    /// A forced refresh can let the next pass skip this account.
    package func staleAt(refreshInterval: TimeInterval) -> Date {
        refreshedAt.addingTimeInterval(refreshInterval * 2)
    }

    init(card: AccountCard, plan: String?, lines: [MetricLine], notice: String? = nil, refreshedAt: Date = Date()) {
        self.init(cardID: card.id, displayName: card.displayName, plan: plan, lines: lines, notice: notice,
                  refreshedAt: refreshedAt)
    }
}

package enum RefreshOutcome: Sendable { case refreshed, failed, cacheHit, skipped, backedOff }

package struct RefreshFailure: Error, Hashable, Sendable {
    package enum Kind: Hashable, Sendable {
        case rateLimited(retryAfter: TimeInterval?)
        case unreachable
        /// No network path, which can pass within seconds. See `URLError.meansOffline`.
        case offline
        case refused
        /// Not tried, because the account's sign-in is being replaced.
        case postponed
    }

    package var message: String
    package var kind: Kind

    package init(message: String, kind: Kind) {
        self.message = message
        self.kind = kind
    }
}

extension RefreshFailure {
    package init(error: Error) {
        let kind: Kind = switch error {
        case ProviderError.rateLimited(let retryAfter): .rateLimited(retryAfter: retryAfter)
        case let error as URLError where error.meansOffline: .offline
        case is URLError, ProviderError.connectionFailed: .unreachable
        case is SignInIsChanging: .postponed
        default: .refused
        }
        self.init(message: error.localizedDescription, kind: kind)
    }
}
