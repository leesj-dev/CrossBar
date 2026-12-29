import Foundation

package struct UsageReadResult: Sendable {
    package let data: Data
    package let hasSnapshots: Bool
}

package enum UsageReaderError: Error, Sendable {
    case unknownProvider(String)
}

@MainActor
package enum UsageReader {
    package static func read(_ defaults: UserDefaults, token: String? = nil) throws -> UsageReadResult {
        read(defaults, accounts: try matchingAccounts(in: defaults, token: token).filter(\.isEnabled))
    }

    /// Only the accounts with these ids, in the order the app lists them. Ids of removed accounts are left out.
    package static func read(_ defaults: UserDefaults, accountIDs: [String]) -> UsageReadResult {
        let wanted = Set(accountIDs)
        return read(defaults, accounts: AccountStore.load(from: defaults).accounts.filter { $0.isEnabled && wanted.contains($0.cardID) })
    }

    /// The ids (`codex@1a2b3c4d`) of the accounts `token` names: every account when it is nil, every account
    /// of a kind when it names one (`codex`), or the one account it names. Case is ignored.
    package static func accountIDs(in defaults: UserDefaults, token: String? = nil) throws -> [String] {
        try matchingAccounts(in: defaults, token: token).filter(\.isEnabled).map(\.cardID)
    }

    /// When the app last fetched each account, as it saved it: to the whole second. An account with no reading,
    /// or whose reading the app would not show, is left out.
    package static func fetchedAt(_ defaults: UserDefaults, accountIDs: [String]) -> [String: Date] {
        let wanted = Set(accountIDs)
        let cards = AccountStore.load(from: defaults).accounts
            .filter { wanted.contains($0.cardID) }
            .map(AccountCard.init(account:))
        return AccountSnapshotCache(userDefaults: defaults).load(for: cards).mapValues(\.refreshedAt)
    }

    static func matches(_ account: Account, token: String) -> Bool {
        let token = token.lowercased()
        return account.cardID == token || account.kind.rawValue == token
    }

    private static func matchingAccounts(in defaults: UserDefaults, token: String?) throws -> [Account] {
        let accounts = AccountStore.load(from: defaults).accounts
        guard let token = token?.lowercased() else { return accounts }
        let matching = accounts.filter { matches($0, token: token) }
        guard !matching.isEmpty else { throw UsageReaderError.unknownProvider(token) }
        return matching
    }

    private static func read(_ defaults: UserDefaults, accounts: [Account]) -> UsageReadResult {
        let registry = CardRegistry(accounts: accounts)
        let snapshots = AccountSnapshotCache(userDefaults: defaults).load(for: registry.cards)
        let data = LimitsEnvelope.encode(LimitsEnvelope.Input(
            registry: registry, refreshInterval: RefreshSetting.interval(in: defaults),
            snapshots: snapshots, accountKeys: AccountKeyStore.published(in: defaults)))
        return UsageReadResult(data: data, hasSnapshots: accounts.contains { snapshots[$0.cardID] != nil })
    }
}
