import CrossBarSeats
import Foundation

/// One app in the Mac's card of the Accounts tab.
struct SeatRow: Identifiable, Equatable {
    /// An account as the card names it.
    struct Name: Equatable {
        let text: String
        /// Nil for an account that was never added to CrossBar.
        let provider: Provider?
    }

    let app: SeatApp
    let current: [Name]
    /// The accounts of the app's menu. Those with a saved sign-in come first.
    let choices: [SeatChoice]
    /// Why the app can't change to any of them now, for the top of the menu.
    let refusal: String?
    /// Why the app's sign-in can't be read, or what a failed change left behind.
    let problem: String?

    var id: SeatApp { app }

    /// The one account there is and already in use leaves nothing to choose.
    var hasMenu: Bool { choices.contains { $0.action != .none || !$0.isRegistered } }

    /// The accounts to sign in to again although nothing says they have to be: a copy can have stopped working
    /// without a sign. The others have "Sign in…" already.
    var signInAgain: [SeatChoice] {
        choices.filter { $0.action != .signIn }.map {
            SeatChoice(key: $0.key, title: $0.title, detail: $0.detail, action: .signIn, isRegistered: $0.isRegistered)
        }
    }

    /// An account that is only in the app has to be added before its limits can show.
    var offersAdding: Bool { choices.contains { !$0.isRegistered } }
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
    /// What is left of its limits, and what choosing it does.
    let detail: String
    let action: Action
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
    var providers: [Provider]
    var keys: [String: AccountKey]
    var limits: (Provider) -> String? = { _ in nil }
    /// Privacy Mode sees a capture. A menu can't blur a name, so it numbers the accounts in the list's order.
    var concealsNames = false

    /// The apps' names say something in the Usage tab only once a provider has accounts to tell apart.
    static func namesApps(for providers: [Provider]) -> Bool {
        let kinds = Set(SeatApp.allCases.map(\.provider))
        let counts = Dictionary(grouping: providers.map(\.kind.rawValue).filter(kinds.contains), by: { $0 }).mapValues(\.count)
        return counts.values.contains { $0 > 1 }
    }

    /// Apps that aren't on this Mac have no row at all.
    var rows: [SeatRow] { states.filter { $0.presence != .notInstalled }.map(row) }

    func title(for key: AccountKey) -> String {
        guard let provider = provider(for: key) else { return "Account \(key.shortName)" }
        guard concealsNames, provider.labelBesideName != nil else { return provider.accountName }
        let siblings = providers.filter { $0.kind == provider.kind }
        return "Account \((siblings.firstIndex(of: provider) ?? 0) + 1)"
    }

    private func provider(for key: AccountKey) -> Provider? { providers.first { keys[$0.id] == key } }

    private func row(_ state: SeatState) -> SeatRow {
        // An account added twice is one account to the app. One without a key can't be told from another.
        var registered: [AccountKey] = []
        for provider in providers where provider.kind.rawValue == state.app.provider {
            guard let key = keys[provider.id], !key.isLocal, !registered.contains(key) else { continue }
            registered.append(key)
        }
        let known = state.ready.union(state.current)
        let others = known.subtracting(registered).sorted { $0.rawValue < $1.rawValue }
        let ready = registered.filter(known.contains) + others
        let choices = (ready + registered.filter { !known.contains($0) }).map { choice($0, in: state) }
        let current = ready.filter(state.current.contains).map { key in
            // The row can blur a name, so it keeps the real one.
            let provider = provider(for: key)
            return SeatRow.Name(text: provider?.accountName ?? title(for: key), provider: provider)
        }
        let refusals = choices.filter(\.isRefused).compactMap { plans[state.app]?[$0.key]?.refusal }
        return SeatRow(
            app: state.app, current: current, choices: choices,
            // Mostly one reason holds for every account; otherwise the first explains the menu well enough.
            refusal: refusals.first.map(shown), problem: state.problem.map(shown))
    }

    private func choice(_ key: AccountKey, in state: SeatState) -> SeatChoice {
        let provider = provider(for: key)
        let plan = plans[state.app]?[key]
        // The account in use isn't ready once its sign-in is known to have ended.
        let action: SeatChoice.Action = !state.ready.contains(key) ? .signIn : state.current.contains(key) ? .none : .change
        let isRefused = action == .change && plan?.refusal != nil
        let effect: String? = switch action {
        case .none: nil
        case .signIn: "Sign in…"
        case .change where isRefused: "Can’t change now"
        case .change: Self.text(plan?.effect ?? state.effect, of: state.app, sessions: plan?.runningSessions ?? 0)
        }
        let about = provider.map { limits($0) ?? "No limits read yet" } ?? "Add it to CrossBar to see its limits"
        return SeatChoice(
            key: key, title: title(for: key), detail: [about, effect].compactMap { $0 }.joined(separator: " · "),
            action: action, isRegistered: provider != nil, isRefused: isRefused)
    }

    private static func text(_ effect: SeatEffect, of app: SeatApp, sessions: Int) -> String {
        switch effect {
        case .immediate: "Changes right away"
        case .opensWindow: "Opens a window"
        case .restartsApp where sessions > 0:
            "Reopens \(app.displayName), ends \(sessions) \(sessions == 1 ? "session" : "sessions")"
        case .restartsApp: "Reopens \(app.displayName)"
        }
    }

    /// Other programs' words can quote an email address.
    func shown(_ message: String) -> String { concealsNames ? SeatsReport.withoutAddresses(message) : message }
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
