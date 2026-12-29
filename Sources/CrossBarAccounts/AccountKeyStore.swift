import CrossBarSeats
import Foundation
import Observation

/// Which `AccountKey` each account on this Mac has. A card id is drawn at random on every Mac, so the key is
/// what an account is recognized by in the apps' sign-ins, in the command line tool and on another Mac.
///
/// The keys are published in the app's settings, where the command line tool reads them. A key holds a digest,
/// so no email address goes there.
@MainActor
@Observable
package final class AccountKeyStore {
    nonisolated static let storageKey = "crossbar.accountKeys.v1"
    nonisolated static let macIDKey = "crossbar.macID.v1"

    /// By card id. An account whose sign-in could not be read yet has none.
    package private(set) var keys: [String: AccountKey]

    @ObservationIgnored private let defaults: UserDefaults
    /// The accounts whose Keychain item was read, or is being read, since the app opened or since their
    /// sign-in was replaced.
    @ObservationIgnored private var read: Set<UUID> = []
    @ObservationIgnored private var added: Set<String> = []
    /// Called when an account's key was found or changed.
    @ObservationIgnored package var didChange: (@MainActor () -> Void)?

    package init(defaults: UserDefaults) {
        self.defaults = defaults
        keys = Self.published(in: defaults)
    }

    nonisolated static func published(in defaults: UserDefaults) -> [String: AccountKey] {
        (defaults.dictionary(forKey: storageKey) as? [String: String] ?? [:]).mapValues(AccountKey.init(rawValue:))
    }

    package func cardIDs(for key: AccountKey) -> [String] { keys.filter { $0.value == key }.keys.sorted() }

    /// The account's sign-in was replaced, so an identity it lacked can be there now.
    package func forget(_ id: UUID) { read.remove(id) }

    /// `identities` are the ones Claude's and ChatGPT's last readings named, by card id. The others are read
    /// from `vault` off the main actor, once each. An account whose item can't be read keeps its last key.
    package func update(_ accounts: [Account], vault: any CredentialVault, identities: [String: String]) async {
        added = Set(accounts.map(\.cardID))
        var next = keys.filter { added.contains($0.key) }
        var unread: [Account] = []
        for account in accounts {
            if account.kind == .antigravity {
                next[account.cardID] = key(for: account, identity: account.antigravityProfile?.email)
            } else if let identity = identities[account.cardID] {
                next[account.cardID] = key(for: account, identity: identity)
            } else if read.insert(account.id).inserted {
                unread.append(account)
            }
        }
        publish(next)
        // One after another, so a Keychain prompt nobody answers holds one thread and not one per account.
        for account in unread {
            let credential = try? await loadOffMainActor { try vault.load(account.id) }
            guard let credential else {
                read.remove(account.id)
                continue
            }
            // Removed while its item was being read.
            guard added.contains(account.cardID) else { continue }
            var next = keys
            next[account.cardID] = key(for: account, identity: credential.signInIdentity)
            publish(next)
        }
    }

    private func key(for account: Account, identity: String?) -> AccountKey {
        if let identity { return AccountKey(provider: account.kind.rawValue, identity: identity) }
        // An identity that was known once still names the account.
        if let known = keys[account.cardID], !known.isLocal { return known }
        return .local(provider: account.kind.rawValue, mac: macID, account: account.id)
    }

    /// Made once and kept, so the keys of accounts without an identity stay the same. The phone page tells Macs
    /// apart by it.
    package var macID: UUID {
        if let saved = defaults.string(forKey: Self.macIDKey).flatMap(UUID.init(uuidString:)) { return saved }
        let made = UUID()
        defaults.set(made.uuidString, forKey: Self.macIDKey)
        return made
    }

    private func publish(_ next: [String: AccountKey]) {
        guard next != keys else { return }
        keys = next
        defaults.set(next.mapValues(\.rawValue), forKey: Self.storageKey)
        didChange?()
    }
}
