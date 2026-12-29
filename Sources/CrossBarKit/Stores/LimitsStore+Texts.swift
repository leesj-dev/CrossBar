import CrossBarAccounts
import Foundation

/// What the dashboard and an account's page say about its readings.
extension LimitsStore {
    func errorMessage(for cardID: String) -> String? {
        backoffs[cardID].flatMap { $0.providerAsked ? nil : $0.message }
    }

    func notice(for cardID: String) -> String? {
        if backoffs[cardID] != nil { return errorMessage(for: cardID) }
        if registry.card(id: cardID)?.needsAntigravitySignIn == true, snapshots[cardID] == nil,
           !refreshingCardIDs.contains(cardID) {
            return "Sign in again with the Antigravity CLI to read usage."
        }
        return snapshots[cardID]?.notice
    }

    /// Why an account needs the user: its page says why and offers Sign In Again.
    /// Old values count only once a refresh has failed. Until then they are waiting for their next read, as on launch.
    func problem(for cardID: String) -> String? {
        notice(for: cardID) ?? (backoffs[cardID] == nil ? nil : stalenessHint(for: cardID))
    }

    func stalenessHint(for cardID: String) -> String? {
        let date = now()
        let backoff = backoffs[cardID]
        if backoff == nil, snapshots[cardID] == nil, registry.card(id: cardID)?.antigravityProfileID != nil {
            return "Choose Refresh or press ⌘R."
        }
        if let backoff, backoff.providerAsked, date < backoff.retryAt {
            let name = registry.card(id: cardID)?.displayName ?? "The provider"
            return "\(name) asked CrossBar to wait. Retrying at \(Formatters.compactClock(backoff.retryAt, now: date))."
        }
        if let snapshot = snapshots[cardID], date >= snapshot.staleAt(refreshInterval: refreshInterval),
           let duration = Formatters.duration(from: snapshot.refreshedAt, to: date) {
            return "Last updated \(duration) ago"
        }
        return backoff?.providerAsked == true ? "Waiting to retry after a rate limit." : nil
    }
}
