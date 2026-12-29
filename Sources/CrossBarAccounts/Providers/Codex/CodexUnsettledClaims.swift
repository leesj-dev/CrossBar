import Foundation

/// ChatGPT's reset claims whose answer never arrived, by account. Such a claim may have spent its credit, and only a retry
/// with the same request and credit doesn't spend another, so they are kept across launches.
@MainActor
package final class CodexUnsettledClaims {
    struct Claim: Codable, Equatable {
        var requestID: String
        var creditID: String
        /// The ChatGPT account that sent it.
        var accountID: String?
        var expiry: Date
    }

    static let storageKey = "crossbar.codexUnsettledClaims.v1"
    private let defaults: UserDefaults?
    private var claims: [String: [Claim]]
    /// The requests of settled claims that may have spent a credit. The popover that sent one still offers it.
    private var usedRequestIDs: Set<String> = []

    package init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        claims = defaults?.data(forKey: Self.storageKey).flatMap { try? JSONDecoder().decode([String: [Claim]].self, from: $0) } ?? [:]
        dropExpired(at: Date())
    }

    func claims(of account: UUID, at now: Date) -> [Claim] {
        dropExpired(at: now)
        return claims[account.uuidString] ?? []
    }

    func add(_ claim: Claim, of account: UUID) {
        claims[account.uuidString, default: []].append(claim)
        save()
    }

    func settle(creditID: String, of account: UUID) {
        keep { $0 != account.uuidString || $1.creditID != creditID }
    }

    /// Forgets a claim nobody knows the end of. Its request must not be sent again for another credit.
    func giveUp(_ claim: Claim, of account: UUID) {
        usedRequestIDs.insert(claim.requestID)
        settle(creditID: claim.creditID, of: account)
    }

    /// `proposed`, unless it was sent for another credit already.
    func newRequestID(_ proposed: String) -> String {
        usedRequestIDs.contains(proposed) ? UUID().uuidString : proposed
    }

    package func forget(_ account: UUID) {
        keep { id, _ in id != account.uuidString }
    }

    /// A credit that is a day past its expiry can't be spent any more.
    private func dropExpired(at now: Date) {
        keep { now.timeIntervalSince($1.expiry) <= 86_400 }
    }

    private func keep(_ isKept: (String, Claim) -> Bool) {
        var kept: [String: [Claim]] = [:]
        for (id, all) in claims {
            let left = all.filter { isKept(id, $0) }
            if !left.isEmpty { kept[id] = left }
        }
        guard kept != claims else { return }
        claims = kept
        save()
    }

    private func save() {
        defaults?.set(try? JSONEncoder().encode(claims), forKey: Self.storageKey)
    }
}
