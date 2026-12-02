import Foundation
import Observation

@MainActor
@Observable
final class AccountStore {
    static let storageKey = "accounts.v1"

    private(set) var accounts: [Account]
    private(set) var lastError: String?
    @ObservationIgnored var didChange: (() -> Void)?
    /// The stored entries this build cannot decode, as JSON values. Saving writes them back after the
    /// accounts, so a build that reads them still finds them.
    @ObservationIgnored private var unreadableEntries: [Any]
    private let defaults: UserDefaults
    let credentialVault: any CredentialVault
    @ObservationIgnored private let makeID: () -> UUID

    init(
        defaults: UserDefaults = .standard,
        vault: any CredentialVault = KeychainCredentialVault(),
        makeID: @escaping () -> UUID = { UUID() }
    ) {
        self.defaults = defaults
        credentialVault = vault
        self.makeID = makeID
        let stored = Self.load(from: defaults)
        accounts = stored.accounts.map { account in
            var named = account
            named.label = Self.name(account.label, for: account.kind)
            return named
        }
        unreadableEntries = stored.unreadableEntries
        let renamed = zip(stored.accounts, accounts).filter { $0.label != $1.label }
        if !renamed.isEmpty {
            AppLog.info(LogTag.auth("accounts"), "named \(renamed.map(\.1.cardID).joined(separator: ", ")), which had no name the dashboard shows")
            persist()
        }
    }

    /// The dashboard leaves out a name that only repeats the provider's, so a blank name or the provider's
    /// own becomes the provider's default account name.
    static func name(_ label: String, for kind: ProviderKind) -> String {
        let name = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name.caseInsensitiveCompare(kind.displayName) == .orderedSame ? "\(kind.displayName) Account" : name
    }

    static func load(from defaults: UserDefaults) -> (accounts: [Account], unreadableEntries: [Any]) {
        guard let data = defaults.data(forKey: storageKey) else { return ([], []) }
        guard let entries = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else {
            AppLog.error(LogTag.auth("accounts"), "cannot read the stored account list, which is not a JSON array")
            return ([], [])
        }
        var accounts: [Account] = []
        var unreadableEntries: [Any] = []
        for (index, entry) in entries.enumerated() {
            do {
                let entryData = try JSONSerialization.data(withJSONObject: entry, options: .fragmentsAllowed)
                accounts.append(try JSONDecoder().decode(Account.self, from: entryData))
            } catch {
                AppLog.error(LogTag.auth("accounts"), "cannot read stored account entry \(index), keeping it unchanged: \(error)")
                unreadableEntries.append(entry)
            }
        }
        return (accounts.sorted { $0.addedAt < $1.addedAt }, unreadableEntries)
    }

    @discardableResult
    func add(kind: ProviderKind, label: String, organization: String? = nil, domain: String? = nil, credential: AccountCredential) -> Account {
        let account = newAccount(kind: kind, label: label, organization: organization, domain: domain)
        do {
            try credentialVault.save(credential, for: account.id)
            accounts.append(account)
            persist()
            didChange?()
        } catch {
            lastError = error.localizedDescription
            AppLog.error(LogTag.auth("accounts"), "could not save account: \(error.localizedDescription)")
        }
        return account
    }

    func rename(_ id: UUID, to label: String) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[index].label = Self.name(label, for: accounts[index].kind)
        persist()
        didChange?()
    }

    func remove(_ id: UUID) {
        guard let accountIndex = accounts.firstIndex(where: { $0.id == id }) else { return }
        do {
            try credentialVault.delete(id)
            accounts.remove(at: accountIndex)
            persist()
            didChange?()
        } catch {
            lastError = error.localizedDescription
            AppLog.error(LogTag.auth("accounts"), "could not remove account credential: \(error.localizedDescription)")
        }
    }

    /// Writes on the main actor, as `add` and `remove` do, so a removal can never fall between the
    /// check that the account is still added and the write. It saves rather than updates: a pasted key
    /// is the whole credential, so it also restores an account whose Keychain item has gone missing.
    func replaceCredential(_ credential: AccountCredential, for id: UUID) throws {
        guard let account = accounts.first(where: { $0.id == id }) else { return }
        try checkForDuplicate(credential, kind: account.kind, organization: account.organization, excluding: id)
        try credentialVault.save(credential, for: id)
    }

    func credential(for id: UUID) throws -> AccountCredential? {
        try credentialVault.load(id)
    }

    /// Matches a direct sign-in by organization or credential identity. A missing Keychain item
    /// cannot match, but an unreadable one cannot establish that the sign-in is distinct.
    func checkForDuplicate(_ credential: AccountCredential, kind: ProviderKind, organization: String?, excluding id: UUID? = nil) throws {
        let identity = credential.identity
        for account in accounts where account.kind == kind && account.id != id {
            if let organization {
                guard account.organization?.caseInsensitiveCompare(organization) == .orderedSame else { continue }
            } else {
                guard account.organization == nil else { continue }
                guard let identity else { return }
                do {
                    guard try credentialVault.load(account.id)?.identity == identity else { continue }
                } catch {
                    AppLog.error(.auth, "\(account.cardID) could not check its Keychain item for a duplicate sign-in: \(error.localizedDescription)")
                    throw ProviderError.unavailable("CrossBar couldn't check the saved sign-in for \(account.label). Check Keychain access and try again.")
                }
            }
            throw ProviderError.unavailable("This account is already added as \(account.label).")
        }
    }

    func account(cardID: String) -> Account? {
        accounts.first { $0.cardID == cardID }
    }

    /// A card id keeps only the first 8 hex digits of the account's id, and two cards with one id crash
    /// the dashboard, so an id whose card id is taken is drawn again.
    private func newAccount(kind: ProviderKind, label: String, organization: String? = nil, domain: String? = nil) -> Account {
        while true {
            let account = Account(
                id: makeID(), kind: kind, label: Self.name(label, for: kind), organization: organization, domain: domain
            )
            if self.account(cardID: account.cardID) == nil { return account }
        }
    }

    private func persist() {
        guard let known = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(accounts)) as? [Any],
              let list = try? JSONSerialization.data(withJSONObject: known + unreadableEntries) else {
            return AppLog.error(LogTag.auth("accounts"), "could not encode the account list")
        }
        defaults.set(list, forKey: Self.storageKey)
    }
}
