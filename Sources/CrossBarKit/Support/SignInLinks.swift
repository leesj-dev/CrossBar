import CrossBarSwitch
import Foundation

/// One Claude or ChatGPT account and the sign-in it stands for.
public struct SignInLink: Equatable, Sendable {
    /// The account's card id (`claude@1a2b3c4d`), as the limits output keys it.
    public let accountID: String
    public let app: SignInApp
    /// The account as `SignInSwitcher` names it, from the account's last reading; nil before its first.
    public let identity: String?
}

/// Whether one account is signed in to its app on this Mac, and whether CrossBar can switch the app to it.
public struct SignInEntry: Equatable, Sendable {
    public let accountID: String
    public let app: SignInApp
    public let active: Bool
    public let switchable: Bool
}

/// Joins CrossBar's accounts to the Claude Code and Codex sign-ins on this Mac. The menu and
/// `crossbar switch` both decide here which account shows as signed in and which offers Switch, so they
/// always agree.
public enum SignInLinks {
    /// The Claude and ChatGPT accounts, in the app's order.
    @MainActor
    public static func read(_ defaults: UserDefaults) -> [SignInLink] {
        let accounts = AccountStore.load(from: defaults).accounts.filter { app(for: $0.kind) != nil }
        let snapshots = ProviderSnapshotCache(userDefaults: defaults)
            .load(for: accounts.map(AccountProviderRuntime.provider(for:)))
        return accounts.compactMap { account in
            app(for: account.kind).map {
                SignInLink(accountID: account.cardID, app: $0, identity: snapshots[account.cardID]?.signInIdentity)
            }
        }
    }

    static func app(for kind: ProviderKind) -> SignInApp? {
        switch kind {
        case .claude: .claude
        case .codex: .codex
        default: nil
        }
    }

    /// An account is active when its app is signed in to it, and switchable when CrossBar holds its saved
    /// sign-in and it isn't active. Two cards for one account (added twice) are both active.
    public static func entries(_ links: [SignInLink], statuses: [SignInApp: SignInStatus]) -> [SignInEntry] {
        links.map { link in
            let status = statuses[link.app]
            return SignInEntry(
                accountID: link.accountID, app: link.app,
                active: status?.isActive(link.identity) ?? false,
                switchable: status?.canSwitch(to: link.identity) ?? false)
        }
    }
}
