import CrossBarSwitch
import Foundation
import Observation

/// Which Claude and ChatGPT card Claude Code, the Claude app and Codex are signed in to on this Mac, and the
/// switch between them. Reading runs `security` and reads files, so it happens off the main actor.
@MainActor
@Observable
final class SwitchStore {
    private(set) var entries: [String: SignInEntry] = [:]
    /// The card being switched to.
    private(set) var switchingAccountID: String?
    /// The last switch's failure, and the card it was for.
    private(set) var failure: (accountID: String, message: String)?
    /// Whether the Claude app is signed in, so it can be signed out to add another account.
    private(set) var isClaudeAppSignedIn = false
    private(set) var isSigningOutOfClaudeApp = false
    private(set) var signOutFailure: String?

    /// A switch or sign-out is running; only one runs at a time.
    var isBusy: Bool { switchingAccountID != nil || isSigningOutOfClaudeApp }

    @ObservationIgnored private let switcher: SignInSwitcher
    @ObservationIgnored private let links: @MainActor () -> [SignInLink]

    init(switcher: SignInSwitcher, links: @escaping @MainActor () -> [SignInLink]) {
        self.switcher = switcher
        self.links = links
    }

    func refresh() async {
        let links = links()
        let apps = Set(links.flatMap(\.kind.apps))
        guard !apps.isEmpty else {
            entries = [:]
            isClaudeAppSignedIn = false
            return
        }
        let switcher = switcher
        let statuses = await Task.detached {
            Dictionary(uniqueKeysWithValues: apps.map { ($0, switcher.status($0)) })
        }.value
        entries = Dictionary(
            SignInLinks.entries(links, statuses: statuses).map { ($0.accountID, $0) }, uniquingKeysWith: { first, _ in first })
        isClaudeAppSignedIn = statuses[.claudeDesktop]?.current != nil
    }

    /// Whether any of these cards (a unified account's members) is the signed-in account.
    func isActive(_ accountIDs: [String]) -> Bool {
        accountIDs.contains { entries[$0]?.active == true }
    }

    /// The card a Switch button signs in to. An active card offers it too while another app of its kind is
    /// signed in elsewhere.
    func switchTarget(_ accountIDs: [String]) -> String? {
        accountIDs.first { entries[$0]?.switchable == true }
    }

    func switchTo(_ accountID: String) async {
        guard !isBusy, let entry = entries[accountID],
              let identity = links().first(where: { $0.accountID == accountID })?.identity else { return }
        switchingAccountID = accountID
        failure = nil
        let switcher = switcher
        do {
            let outcome = try await Task.detached { try await switcher.switchAccount(entry.kind, identity: identity) }.value
            AppLog.info(.auth, "\(entry.kind.rawValue) sign-ins switched to \(accountID) (\(outcome.rawValue))")
        } catch {
            failure = (accountID, error.localizedDescription)
            AppLog.error(.auth, "\(entry.kind.rawValue) sign-in switch to \(accountID) failed: \(error.localizedDescription)")
        }
        switchingAccountID = nil
        await refresh()
    }

    /// Reopens the Claude app signed out, keeping the account's saved sign-in, so another account can be added.
    func signOutOfClaudeApp() async {
        guard !isBusy else { return }
        isSigningOutOfClaudeApp = true
        signOutFailure = nil
        let switcher = switcher
        do {
            try await Task.detached { try await switcher.signOutOfClaudeApp() }.value
            AppLog.info(.auth, "Claude app signed out on this Mac to add an account")
        } catch {
            signOutFailure = error.localizedDescription
            AppLog.error(.auth, "Claude app sign-out failed: \(error.localizedDescription)")
        }
        isSigningOutOfClaudeApp = false
        await refresh()
    }
}
