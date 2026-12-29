import CrossBarAccounts
import CrossBarSeats
import Foundation

/// `crossbar accounts`: which account each app on this Mac is signed in to, and `crossbar accounts use`,
/// which changes one of them. The running app does both.
@MainActor
enum AccountsCommand {
    static let schema = "crossbar.accounts.v1"

    struct Output {
        var text: String
        var code: Int32
        var message: String?
    }

    // MARK: Listing

    static func list(
        json: Bool, accounts: [AccountEntry], macID: String?, lastReport: () -> SeatsReport?, clock: any RefreshClock,
        channel: any SeatsChannel
    ) async -> Output {
        let print = { (report: SeatsReport?) in json ? encode(accounts, macID, report) : summary(accounts, report) }
        guard case .answered(let reply) = await SeatsWait.read.run(.state, clock: clock, channel: channel) else {
            return Output(text: print(lastReport()), code: ExitCode.appNotRunning,
                          message: "CrossBar is not running or did not answer; printed the last state it saved")
        }
        return Output(text: print(reply.report), code: ExitCode.printed)
    }

    private static func encode(_ accounts: [AccountEntry], _ macID: String?, _ report: SeatsReport?) -> String {
        var entries: [String: Any] = [:]
        for account in accounts {
            var entry: [String: Any] = ["provider": account.provider, "name": account.name]
            entry["key"] = account.key?.rawValue
            entries[account.cardID] = entry
        }
        let apps = (report?.states ?? []).map { state in
            var entry: [String: Any] = [
                "app": state.app.rawValue, "presence": state.presence.rawValue, "effect": state.effect.rawValue,
                "current": state.current.map(\.rawValue).sorted(), "ready": state.ready.map(\.rawValue).sorted()
            ]
            entry["problem"] = state.problem
            return entry
        }
        var root: [String: Any] = ["schema": schema, "accounts": entries, "apps": apps]
        root["mac"] = macID
        root["savedAt"] = (report?.savedAt).map { $0.formatted(.iso8601) }
        let data = try? JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    private static func summary(_ accounts: [AccountEntry], _ report: SeatsReport?) -> String {
        var lines: [String] = []
        for state in report?.states ?? [] where state.presence != .notInstalled {
            let current = state.current.map { describe($0, accounts) }.sorted().joined(separator: ", ")
            lines.append("\(state.app.rawValue): \(current.isEmpty ? "no account" : current)"
                + (state.presence == .unused ? " (not used)" : ""))
            let others = state.ready.subtracting(state.current).map { describe($0, accounts) }.sorted()
            if !others.isEmpty { lines.append("  can change to: \(others.joined(separator: ", "))") }
            if let problem = state.problem { lines.append("  \(problem)") }
        }
        if !lines.isEmpty, !accounts.isEmpty { lines.append("") }
        lines += accounts.map { "\($0.cardID)  \($0.key?.rawValue ?? "not read yet")  \($0.name)" }
        return lines.isEmpty ? "no accounts yet" : lines.joined(separator: "\n")
    }

    private static func describe(_ key: AccountKey, _ accounts: [AccountEntry]) -> String {
        guard let account = accounts.first(where: { $0.key == key }) else {
            return "Account \(key.shortName) (\(key.rawValue))"
        }
        return "\(account.name) (\(account.cardID))"
    }

    // MARK: Changing

    static func use(
        app name: String, account: String, endsSessions: Bool, accounts: [AccountEntry], clock: any RefreshClock,
        channel: any SeatsChannel
    ) async throws -> Output {
        guard let app = SeatApp.allCases.first(where: { $0.rawValue.lowercased() == name.lowercased() }) else {
            throw CLIError.usage("Unknown app: \(name). Apps: \(SeatApp.allCases.map(\.rawValue).joined(separator: ", ")).")
        }
        let key: AccountKey
        if let entry = accounts.first(where: { $0.cardID == account }) {
            guard let known = entry.key, !known.isLocal else {
                return Output(text: "", code: ExitCode.changeFailed,
                              message: "CrossBar doesn't know which sign-in \(account) is. Refresh it in CrossBar first.")
            }
            key = known
        } else {
            key = AccountKey(rawValue: account)
            // Apps can be signed in to accounts that were never added to CrossBar, so any key can be named.
            guard account.contains(":") else { throw CLIError.usage("No account \(account). Run 'crossbar accounts' to list them.") }
        }
        guard key.provider == app.provider else {
            throw CLIError.usage("\(app.displayName) can't use \(account).")
        }
        switch await SeatsWait.change.run(.use(app, key, endsSessions: endsSessions), clock: clock, channel: channel) {
        case .appNotRunning:
            return Output(text: "", code: ExitCode.appNotRunning,
                          message: "CrossBar is not running or did not answer, so nothing was changed. Open CrossBar and try again.")
        case .timedOut:
            return Output(text: "", code: ExitCode.timedOut,
                          message: "CrossBar has not finished the change yet. Run 'crossbar accounts' to see how it ends.")
        case .answered(let reply):
            if let error = reply.error { return Output(text: "", code: ExitCode.changeFailed, message: error) }
            let verb = reply.outcome == .alreadyActive ? "already uses" : "now uses"
            return Output(text: "\(app.displayName) \(verb) \(describe(key, accounts))", code: ExitCode.printed)
        }
    }
}
