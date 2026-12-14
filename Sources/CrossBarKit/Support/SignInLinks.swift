import CrossBarSwitch
import Foundation

/// One Claude or ChatGPT account and the sign-in it stands for.
public struct SignInLink: Equatable, Sendable {
    /// The account's card id (`claude@1a2b3c4d`), as the limits output keys it.
    public let accountID: String
    public let kind: SignInKind
    /// The account as `SignInSwitcher` names it, from the account's last reading; nil before its first.
    public let identity: String?
}

/// Whether an app of its kind on this Mac is signed in to one account, and whether CrossBar can switch an
/// app to it.
public struct SignInEntry: Equatable, Sendable {
    public let accountID: String
    public let kind: SignInKind
    public let active: Bool
    public let switchable: Bool
}

/// Joins CrossBar's accounts to the Claude Code, Claude app and Codex sign-ins on this Mac. The menu and
/// `crossbar switch` both decide here which account shows as signed in and which offers Switch, so they
/// always agree.
public enum SignInLinks {
    /// The Claude and ChatGPT accounts, in the app's order.
    @MainActor
    public static func read(_ defaults: UserDefaults) -> [SignInLink] {
        let accounts = AccountStore.load(from: defaults).accounts.filter { kind(for: $0.kind) != nil }
        let snapshots = ProviderSnapshotCache(userDefaults: defaults)
            .load(for: accounts.map(AccountProviderRuntime.provider(for:)))
        return accounts.compactMap { account in
            kind(for: account.kind).map {
                SignInLink(accountID: account.cardID, kind: $0, identity: snapshots[account.cardID]?.signInIdentity)
            }
        }
    }

    static func kind(for kind: ProviderKind) -> SignInKind? {
        switch kind {
        case .claude: .claude
        case .codex: .codex
        default: nil
        }
    }

    /// An account is active when any app of its kind is signed in to it, and switchable when an app of its
    /// kind is signed in elsewhere (or signed out) and CrossBar holds that app's saved sign-in for it. So
    /// while Claude Code and the Claude app are on different accounts, each of the two shows as active, and
    /// each offers Switch to bring the other app over. Two cards for one account (added twice) are both active.
    public static func entries(_ links: [SignInLink], statuses: [SignInApp: SignInStatus]) -> [SignInEntry] {
        links.map { link in
            let apps = link.kind.apps.compactMap { statuses[$0] }
            return SignInEntry(
                accountID: link.accountID, kind: link.kind,
                active: apps.contains { $0.isActive(link.identity) },
                switchable: apps.contains { $0.canSwitch(to: link.identity) })
        }
    }
}
