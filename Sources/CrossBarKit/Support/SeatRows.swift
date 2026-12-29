import CrossBarAccounts
import CrossBarSeats
import Foundation

/// One app in the Mac's card of the Accounts tab.
struct SeatRow: Identifiable, Equatable {
    /// An account as the card names it.
    struct Name: Equatable {
        let text: String
        /// Privacy Mode hides it, unlike a provider's name or the start of a key.
        let isPrivate: Bool
    }

    let app: SeatApp
    let current: [Name]
    /// The accounts of the app's menu. Those with a saved sign-in come first.
    let choices: [SeatChoice]
    /// Why the app can't change to any of them now, for the top of the menu.
    let refusal: String?
    /// Why the app's sign-in can't be read, or what a failed change left behind.
    let problem: String?
    /// Nobody can sign in to an app on another Mac from here.
    var isElsewhere = false

    var id: SeatApp { app }

    /// The only account can still be signed in to again.
    var hasMenu: Bool { isElsewhere ? choices.contains { $0.action == .change } : !choices.isEmpty }

    /// An account that is only in the app has to be added before its limits can show.
    var offersAdding: Bool { !isElsewhere && choices.contains { !$0.isRegistered } }
}

struct SeatChoice: Identifiable, Equatable {
    enum Action: Equatable {
        /// The account is in use.
        case none
        case change
        case signIn
    }

    let key: AccountKey
    let title: String
    /// What is left of its limits, and what choosing it does beyond changing the account.
    let detail: String
    let action: Action
    /// Its address as far as CrossBar knows it, to fill in where the user signs in. Not shown.
    var email: String?
    var isRegistered = true
    var isRefused = false

    var id: AccountKey { key }
}

/// Puts the apps' sign-ins and CrossBar's accounts together into what the Accounts tab shows.
@MainActor
struct SeatRows {
    var states: [SeatState]
    var plans: [SeatApp: [AccountKey: ChangePlan]] = [:]
    /// CrossBar's accounts in the user's order, and their keys by card id.
    var cards: [AccountCard]
    var keys: [String: AccountKey]
    /// The addresses of accounts that are only in an app.
    var addresses: [AccountKey: String] = [:]
    var limits: (AccountCard) -> String? = { _ in nil }
    /// The apps are on another Mac.
    var isElsewhere = false
    /// Privacy Mode sees a capture. A menu can't blur a name, so it numbers the accounts in the list's order.
    var concealsNames = false

    /// The apps' names say something in the Usage tab only once a provider has accounts to tell apart.
    static func namesApps(for cards: [AccountCard]) -> Bool {
        let kinds = Set(SeatApp.allCases.map(\.provider))
        let counts = Dictionary(grouping: cards.map(\.kind.rawValue).filter(kinds.contains), by: { $0 }).mapValues(\.count)
        return counts.values.contains { $0 > 1 }
    }

    /// Apps that aren't on this Mac have no row at all.
    var rows: [SeatRow] { states.filter { $0.presence != .notInstalled }.map(row) }

    func title(for key: AccountKey) -> String {
        guard let card = card(for: key) else {
            return (concealsNames ? nil : addresses[key]) ?? "Account \(key.shortName)"
        }
        guard concealsNames, card.labelBesideName != nil else { return card.accountName }
        let siblings = cards.filter { $0.kind == card.kind }
        return "Account \((siblings.firstIndex(of: card) ?? 0) + 1)"
    }

    /// A title for a sentence under an app, where one that is longer than a line would break inside a word.
    /// An address doesn't wrap, so its limit leaves room for "Sign in to" beside it.
    func shortTitle(for key: AccountKey) -> String {
        let title = title(for: key)
        let limit = title.contains("@") ? 28 : 36
        guard title.count > limit else { return title }
        let head = title.prefix(limit - 1)
        guard title.contains("@") else { return head[..<(head.lastIndex(of: " ") ?? head.endIndex)] + "…" }
        // An address says who it is at both ends. The invisible character keeps a line from ending between them.
        return "\(title.prefix(limit / 2 - 1))…\u{2060}\(title.suffix(limit / 2))"
    }

    private func card(for key: AccountKey) -> AccountCard? { cards.first { keys[$0.id] == key } }

    private func row(_ state: SeatState) -> SeatRow {
        // An account added twice is one account to the app. One without a key can't be told from another.
        var registered: [AccountKey] = []
        for card in cards where card.kind.rawValue == state.app.provider {
            guard let key = keys[card.id], !key.isLocal, !registered.contains(key) else { continue }
            registered.append(key)
        }
        let known = state.ready.union(state.current)
        let others = known.subtracting(registered).sorted { $0.rawValue < $1.rawValue }
        let ready = registered.filter(known.contains) + others
        let choices = (ready + registered.filter { !known.contains($0) }).map { choice($0, in: state) }
            .filter { !isElsewhere || $0.action != .signIn }
        let current = ready.filter(state.current.contains).map { key in
            // The row can blur a name, so it keeps the real one.
            guard let card = card(for: key) else {
                return SeatRow.Name(text: addresses[key] ?? title(for: key), isPrivate: addresses[key] != nil)
            }
            return SeatRow.Name(text: card.accountName, isPrivate: card.labelBesideName != nil)
        }
        let refusals = choices.filter(\.isRefused).compactMap { plans[state.app]?[$0.key]?.refusal }
        return SeatRow(
            app: state.app, current: current, choices: choices,
            // Mostly one reason holds for every account; otherwise the first explains the menu well enough.
            refusal: refusals.first.map(shown), problem: state.problem.map(shown), isElsewhere: isElsewhere)
    }

    private func choice(_ key: AccountKey, in state: SeatState) -> SeatChoice {
        let card = card(for: key)
        let plan = plans[state.app]?[key]
        // The account in use isn't ready once its sign-in is known to have ended.
        let action: SeatChoice.Action = !state.ready.contains(key) ? .signIn : state.current.contains(key) ? .none : .change
        // Antigravity is signed out before another account signs in, which needs the current sign-in saved. With a
        // problem that fails, and its reason already shows under the app, so choosing would seem to do nothing.
        let isBlocked = action == .signIn && state.app == .antigravity && state.problem != nil
        let isRefused = isBlocked || (action == .change && plan?.refusal != nil)
        // Choosing an account to sign in to is the item's title, and why a dimmed one can't be chosen is above
        // them all, so neither is said again here.
        let isEnded = action == .signIn && state.ended?.contains(key) == true
        let effect: String? = switch action {
        case .none, .signIn: nil
        case .change where isRefused: nil
        case .change: Self.text(plan?.effect ?? state.effect, of: state.app)
        }
        let about = card.map { $0.isEnabled ? limits($0) ?? "Limits not available yet" : "Disabled" }
            ?? (isElsewhere ? nil : "Add it to CrossBar to see its limits")
        return SeatChoice(
            key: key, title: title(for: key), detail: [isEnded ? "Sign-in expired" : nil, about, effect].compactMap { $0 }.joined(separator: " · "),
            action: action, email: addresses[key] ?? card?.accountLabel.flatMap { $0.contains("@") ? $0 : nil },
            isRegistered: card != nil, isRefused: isRefused)
    }

    private static func text(_ effect: SeatEffect, of app: SeatApp) -> String? {
        switch effect {
        case .immediate: nil
        case .opensWindow: "Opens a window"
        case .restartsApp: "Reopens \(app.displayName)"
        }
    }

    /// Other programs' words can quote an email address. The command line tool prints the same messages with
    /// plain apostrophes.
    func shown(_ message: String) -> String {
        (concealsNames ? SeatsReport.withoutAddresses(message) : message).replacingOccurrences(of: "'", with: "’")
    }
}

extension String {
    /// Broken into lines of about `width` characters: a menu item is one line, however long.
    func wrapped(at width: Int) -> [String] {
        var lines: [String] = []
        for word in split(separator: " ") {
            if let last = lines.last, last.count + word.count < width {
                lines[lines.count - 1] = last + " " + word
            } else {
                lines.append(String(word))
            }
        }
        return lines
    }
}

/// Who on this Mac is signed in to an account.
enum SeatAppMark: Hashable {
    /// All the provider's apps that are signed in, which the Mac itself stands for.
    case mac([SeatApp])
    /// One app, while another of the provider is on a different account.
    case app(SeatApp)

    var apps: [SeatApp] {
        switch self {
        case .mac(let apps): apps
        case .app(let app): [app]
        }
    }

    var symbol: String {
        switch self {
        case .mac: "laptopcomputer"
        case .app(let app): app == .claudeApp ? "macwindow" : "terminal"
        }
    }

    var tooltip: String { "\(Self.names(apps)) \(apps.count == 1 ? "uses" : "use") this account" }

    static func names(_ apps: [SeatApp]) -> String {
        apps.map(\.displayName).formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
    }
}
