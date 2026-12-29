import CrossBarSeats
import Foundation

/// One Claude or ChatGPT account and the key its sign-in has.
package struct SignInLink: Equatable, Sendable {
    /// The account's card id (`claude@1a2b3c4d`), as the limits output keys it.
    package let accountID: String
    package let kind: SignInKind
    /// Nil while CrossBar doesn't know which sign-in the account is.
    package let key: AccountKey?
}

/// Whether an app of its kind on this Mac is signed in to one account, and whether an app can be changed to it.
package struct SignInEntry: Equatable, Sendable {
    package let accountID: String
    package let kind: SignInKind
    package let active: Bool
    package let switchable: Bool
}

/// The view `crossbar switch` has of the apps on this Mac: Claude Code and the Claude app taken together, by
/// card id. It is kept for AgentsView, which reads and changes accounts through that command; everything
/// else looks at each app on its own.
package enum SignInLinks {
    /// The Claude and ChatGPT accounts, in the app's order.
    @MainActor
    package static func read(_ defaults: UserDefaults) -> [SignInLink] {
        AccountDirectory.read(defaults).compactMap { account in
            SignInKind(rawValue: account.provider).map {
                SignInLink(accountID: account.cardID, kind: $0, key: account.key.flatMap { $0.isLocal ? nil : $0 })
            }
        }
    }

    /// An account is active when any app of its kind is signed in to it, and switchable when an app of its
    /// kind is signed in elsewhere (or signed out) and CrossBar holds that app's saved sign-in for it. So
    /// while Claude Code and the Claude app are on different accounts, each of the two is active, and each is
    /// switchable to bring the other app over. Two cards for one account (added twice) are both active.
    package static func entries(_ links: [SignInLink], states: [SeatState]) -> [SignInEntry] {
        links.map { link in
            let seats = states.filter { link.kind.apps.contains($0.app) }
            return SignInEntry(
                accountID: link.accountID, kind: link.kind,
                active: link.key.map { key in seats.contains { $0.current.contains(key) } } ?? false,
                switchable: link.key.map { key in
                    seats.contains { $0.ready.contains(key) && !$0.current.contains(key) }
                } ?? false)
        }
    }
}
