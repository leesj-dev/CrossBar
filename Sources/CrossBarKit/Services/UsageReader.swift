import Foundation

public struct UsageReadResult: Sendable {
    public let data: Data
    public let hasSnapshots: Bool
}

public enum UsageReaderError: Error, Sendable {
    case unknownProvider(String)
}

@MainActor
public enum UsageReader {
    public static func read(_ defaults: UserDefaults, providerID: String? = nil) throws -> UsageReadResult {
        read(defaults, accounts: try matchingAccounts(in: defaults, providerID: providerID))
    }

    /// Only the accounts with these ids, in the order the app lists them. Ids of removed accounts are left out.
    public static func read(_ defaults: UserDefaults, accountIDs: [String]) -> UsageReadResult {
        let wanted = Set(accountIDs)
        return read(defaults, accounts: AccountStore.load(from: defaults).accounts.filter { wanted.contains($0.cardID) })
    }

    /// The ids (`codex@1a2b3c4d`) of the accounts `providerID` names: every account when it is nil, every account
    /// of a kind when it names one (`codex`), or the one account it names. Case is ignored.
    public static func accountIDs(in defaults: UserDefaults, providerID: String? = nil) throws -> [String] {
        try matchingAccounts(in: defaults, providerID: providerID).map(\.cardID)
    }

    /// When the app last fetched each account, as it saved it: to the whole second. An account with no reading,
    /// or whose reading the app would not show, is left out.
    public static func fetchedAt(_ defaults: UserDefaults, accountIDs: [String]) -> [String: Date] {
        let wanted = Set(accountIDs)
        let providers = AccountStore.load(from: defaults).accounts
            .filter { wanted.contains($0.cardID) }
            .map(AccountProviderRuntime.provider(for:))
        return ProviderSnapshotCache(userDefaults: defaults).load(for: providers).mapValues(\.refreshedAt)
    }

    static func matches(_ account: Account, token: String) -> Bool {
        let token = token.lowercased()
        return account.cardID == token || account.kind.rawValue == token
    }

    private static func matchingAccounts(in defaults: UserDefaults, providerID: String?) throws -> [Account] {
        let accounts = AccountStore.load(from: defaults).accounts
        guard let token = providerID?.lowercased() else { return accounts }
        let matching = accounts.filter { matches($0, token: token) }
        guard !matching.isEmpty else { throw UsageReaderError.unknownProvider(token) }
        return matching
    }

    private static func read(_ defaults: UserDefaults, accounts: [Account]) -> UsageReadResult {
        let registry = WidgetRegistry(
            providers: accounts.map(AccountProviderRuntime.provider(for:)),
            descriptors: accounts.flatMap(AccountProviderRuntime.widgetDescriptors(for:))
        )
        let snapshots = ProviderSnapshotCache(userDefaults: defaults).load(for: registry.providers)
        let data = LimitsEnvelope.encode(LimitsEnvelope.Input(
            registry: registry, snapshots: snapshots, accountKeys: AccountKeyStore.published(in: defaults)))
        return UsageReadResult(data: data, hasSnapshots: accounts.contains { snapshots[$0.cardID] != nil })
    }
}
