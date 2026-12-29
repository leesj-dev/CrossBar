import Foundation
import Observation

@MainActor
@Observable
package final class AccountStore {
    static let storageKey = "accounts.v1"

    package private(set) var accounts: [Account]
    /// The accounts being removed. Deleting a sign-in can take as long as a Keychain prompt stays open.
    package private(set) var removing: Set<UUID> = []
    /// The stored list couldn't be read, and no account has been added since.
    package private(set) var isListUnreadable: Bool
    @ObservationIgnored package var didChange: (() -> Void)?
    @ObservationIgnored package var didRemove: ((UUID) -> Void)?
    /// The stored entries this build cannot decode, as JSON values. Saving writes them back after the
    /// accounts, so a build that reads them still finds them.
    @ObservationIgnored private var unreadableEntries: [Any]
    private let defaults: UserDefaults
    package let credentialVault: any CredentialVault
    @ObservationIgnored private let makeID: () -> UUID
    /// Keeps the Antigravity profile that a sign-in made.
    private let acceptProfile: @Sendable (UUID) throws -> Void
    private let removeProfile: @Sendable (UUID) throws -> Void
    /// Whether a sign-in is being written or deleted, with the list still to follow.
    @ObservationIgnored package private(set) var isChanging = false
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []

    package init(
        defaults: UserDefaults,
        vault: any CredentialVault,
        acceptProfile: @escaping @Sendable (UUID) throws -> Void,
        removeProfile: @escaping @Sendable (UUID) throws -> Void,
        makeID: @escaping () -> UUID = { UUID() }
    ) {
        self.defaults = defaults
        credentialVault = vault
        self.acceptProfile = acceptProfile
        self.removeProfile = removeProfile
        self.makeID = makeID
        let stored = Self.load(from: defaults, keepOriginal: true)
        accounts = stored.accounts.map { account in
            var named = account
            if account.kind.formerName == nil || account.label.trimmed.isEmpty {
                named.label = Self.name(account.label, for: account.kind)
            }
            return named
        }
        unreadableEntries = stored.unreadableEntries
        isListUnreadable = !stored.isReadable
        let renamed = zip(stored.accounts, accounts).filter { $0.label != $1.label }
        if !renamed.isEmpty {
            AppLog.info(LogTag.auth("accounts"), "named \(renamed.map(\.1.cardID).joined(separator: ", ")), which had no name the dashboard shows")
            persist()
        }
    }

    /// The dashboard leaves out a name that only repeats the provider's, so a blank name or the provider's
    /// own becomes the provider's default account name.
    static func name(_ label: String, for kind: ProviderKind) -> String {
        let name = label.trimmed
        return name.isEmpty || name.caseInsensitiveCompare(kind.displayName) == .orderedSame ? kind.defaultAccountName : name
    }

    static func load(
        from defaults: UserDefaults, keepOriginal: Bool = false
    ) -> (accounts: [Account], unreadableEntries: [Any], isReadable: Bool) {
        guard let original = defaults.object(forKey: storageKey) else { return ([], [], true) }
        guard let data = original as? Data, let entries = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else {
            AppLog.error(LogTag.auth("accounts"), "cannot read the stored account list, which is not a JSON array")
            if keepOriginal {
                var suffix = ".unreadable"
                var number = 1
                while let previous = defaults.object(forKey: storageKey + suffix) as? NSObject {
                    if previous.isEqual(original) { return ([], [], false) }
                    number += 1
                    suffix = ".unreadable.\(number)"
                }
                // The first account-key update drops keys for accounts missing from the list.
                let keys = AccountKeyStore.storageKey
                if let saved = defaults.object(forKey: keys), defaults.object(forKey: keys + suffix) == nil {
                    defaults.set(saved, forKey: keys + suffix)
                }
                defaults.set(original, forKey: storageKey + suffix)
                AppLog.error(LogTag.auth("accounts"), "kept the original account list under \(storageKey + suffix)")
            }
            return ([], [], false)
        }
        var cardIDs = Set<String>()
        // The Keychain item goes by the whole id.
        var ids = Set<UUID>()
        var accounts: [Account] = []
        var unreadableEntries: [Any] = []
        for (index, entry) in entries.enumerated() {
            do {
                let entryData = try JSONSerialization.data(withJSONObject: entry, options: .fragmentsAllowed)
                var account = try JSONDecoder().decode(Account.self, from: entryData)
                guard !cardIDs.contains(account.cardID), !ids.contains(account.id) else {
                    AppLog.error(LogTag.auth("accounts"), "duplicate card at entry \(index), keeping it unchanged")
                    unreadableEntries.append(entry)
                    continue
                }
                cardIDs.insert(account.cardID)
                ids.insert(account.id)
                if account.kind != .antigravity { account.antigravityProfile = nil }
                accounts.append(account)
            } catch {
                AppLog.error(LogTag.auth("accounts"), "cannot read stored account entry \(index), keeping it unchanged: \(error)")
                unreadableEntries.append(entry)
            }
        }
        let profiles = accounts.compactMap { $0.antigravityProfile?.id }
        let counts = Dictionary(profiles.map { ($0, 1) }, uniquingKeysWith: +)
        for index in accounts.indices {
            guard let id = accounts[index].antigravityProfile?.id, counts[id] != 1 else { continue }
            AppLog.error(LogTag.auth("antigravity"), "shared profile for \(accounts[index].cardID), please sign in again")
            accounts[index].antigravityProfile = nil
        }
        return (accounts.sorted { $0.addedAt < $1.addedAt }, unreadableEntries, true)
    }

    /// The Antigravity profiles the stored list names, entries this build can't decode included. Nil when the
    /// list can't be read.
    package static func storedProfileIDs(in defaults: UserDefaults) -> Set<UUID>? {
        let stored = defaults.object(forKey: storageKey) ?? Data("[]".utf8)
        guard let data = stored as? Data, let entries = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return nil }
        return Set(entries.compactMap { entry -> UUID? in
            let profile = (entry as? [String: Any])?["antigravityProfile"] as? [String: Any]
            return (profile?["id"] as? String).flatMap(UUID.init)
        })
    }

    /// Runs one change at a time. A change waits for the Keychain off the main actor, where a prompt can keep it, and
    /// no other may alter the accounts meanwhile. One that began to write is finished even when it's cancelled, so the
    /// list and the Keychain agree.
    private func inTurn<T: Sendable>(_ change: @MainActor () async throws -> T) async throws -> T {
        if isChanging { await withCheckedContinuation { waiting.append($0) } }
        isChanging = true
        defer { if waiting.isEmpty { isChanging = false } else { waiting.removeFirst().resume() } }
        try Task.checkCancellation()
        return try await change()
    }

    package func finishChanges() async { try? await inTurn {} }

    @discardableResult
    package func add(
        kind: ProviderKind, label: String, organization: String? = nil, domain: String? = nil, credential: AccountCredential
    ) async throws -> Account {
        try await inTurn {
            try await checkForDuplicate(credential, kind: kind, organization: organization)
            try Task.checkCancellation()
            var account = newAccount(kind: kind, label: label, organization: organization, domain: domain)
            if case .antigravity(let profile) = credential {
                account.antigravityProfile = profile
            } else {
                do {
                    try await loadOffMainActor { [credentialVault, id = account.id] in try credentialVault.save(credential, for: id) }
                } catch {
                    AppLog.error(LogTag.auth("accounts"), "could not save account: \(error.localizedDescription)")
                    throw error
                }
            }
            accounts.append(account)
            isListUnreadable = false
            persist()
            didChange?()
            return account
        }
    }

    package func rename(_ id: UUID, to label: String) {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
        accounts[index].label = Self.name(label, for: accounts[index].kind)
        persist()
        didChange?()
    }

    package func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let index = accounts.firstIndex(where: { $0.id == id }), accounts[index].isEnabled != enabled else { return }
        accounts[index].isPaused = enabled ? nil : true
        persist()
        didChange?()
    }

    package func remove(_ id: UUID) async throws {
        guard removing.insert(id).inserted else { return }
        defer { removing.remove(id) }
        try await inTurn {
            guard let account = accounts.first(where: { $0.id == id }) else { return }
            do {
                try await removeSignIn(for: account)
            } catch {
                AppLog.error(LogTag.auth("accounts"), "could not remove account credential: \(error.localizedDescription)")
                throw error
            }
            accounts.removeAll { $0.id == id }
            // A copy of the entry would bring it back without its sign-in.
            unreadableEntries.removeAll { (($0 as? [String: Any])?["id"] as? String).flatMap(UUID.init) == id }
            persist()
            didRemove?(id)
            didChange?()
        }
    }

    /// Changes nothing if the account was removed meanwhile. It saves rather than updates: a pasted key
    /// is the whole credential, so it also restores an account whose Keychain item has gone missing.
    package func replaceCredential(_ credential: AccountCredential, for id: UUID) async throws {
        try await inTurn {
            guard let account = accounts.first(where: { $0.id == id }) else { return }
            try await checkForDuplicate(credential, kind: account.kind, organization: account.organization, excluding: id)
            try Task.checkCancellation()
            if case .antigravity(let profile) = credential {
                if account.antigravityProfile?.id != profile.id { try await removeSignIn(for: account) }
                // The account can have been renamed or moved in the list meanwhile, but not removed.
                guard let index = accounts.firstIndex(where: { $0.id == id }) else { return }
                accounts[index].antigravityProfile = profile
                persist()
                didChange?()
            } else {
                try await loadOffMainActor { [credentialVault] in try credentialVault.save(credential, for: id) }
            }
        }
    }

    private func removeSignIn(for account: Account) async throws {
        if let profile = account.antigravityProfile {
            try await loadOffMainActor { [removeProfile] in try removeProfile(profile.id) }
        } else {
            try await loadOffMainActor { [credentialVault] in try credentialVault.delete(account.id) }
        }
    }

    /// Keeps the Antigravity profile that a sign-in made if an account has it now, and deletes it otherwise, also when the
    /// sign-in was cancelled. A failure is only logged: the next launch settles what is left.
    package func finishSignIn(_ credential: AccountCredential) {
        guard case .antigravity(let profile) = credential else { return }
        Task {
            do {
                try await inTurn {
                    let isUsed = accounts.contains { $0.antigravityProfile?.id == profile.id }
                    try await loadOffMainActor { [acceptProfile, removeProfile] in
                        try isUsed ? acceptProfile(profile.id) : removeProfile(profile.id)
                    }
                }
            } catch {
                AppLog.error(LogTag.auth("antigravity"), "could not finish sign-in")
            }
        }
    }

    package func credential(for id: UUID) async throws -> AccountCredential? {
        if let account = accounts.first(where: { $0.id == id }), account.kind == .antigravity {
            return account.antigravityProfile.map(AccountCredential.antigravity)
        }
        return try await loadOffMainActor { [credentialVault] in try credentialVault.load(id) }
    }

    /// Matches a direct sign-in by organization or credential identity. A missing Keychain item
    /// cannot match, but an unreadable one cannot establish that the sign-in is distinct.
    package func checkForDuplicate(
        _ credential: AccountCredential, kind: ProviderKind, organization: String?, excluding id: UUID? = nil
    ) async throws {
        let identity = credential.identity
        for account in accounts where account.kind == kind && account.id != id {
            if let organization {
                guard account.organization?.caseInsensitiveCompare(organization) == .orderedSame else { continue }
            } else {
                guard account.organization == nil else { continue }
                guard let identity else { return }
                do {
                    guard try await self.credential(for: account.id)?.identity == identity else { continue }
                } catch {
                    AppLog.error(.auth, "\(account.cardID) could not check its Keychain item for a duplicate sign-in: \(error.localizedDescription)")
                    throw ProviderError.unavailable("CrossBar couldn't check the saved sign-in for \(account.label). Check Keychain access and try again.")
                }
            }
            throw ProviderError.unavailable("This account is already added as \(account.label).")
        }
    }

    package func account(cardID: String) -> Account? {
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
