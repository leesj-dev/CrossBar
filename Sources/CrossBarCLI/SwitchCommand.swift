import CrossBarAccounts
import CrossBarSeats
import Foundation

/// `crossbar switch [account]`: print which Claude and ChatGPT account Claude Code, the Claude app and Codex
/// are signed in to on this Mac, or first change every app of the named account's kind to it, then print it.
/// It stays as it was before `crossbar accounts` for AgentsView, and has the running app do the work.
@MainActor
enum SwitchCommand {
    static let schema = "crossbar.switch.v1"

    struct Output {
        var data: Data
        var code: Int32
        var message: String?
    }

    /// `lastReport` rereads what the app saved last, for when it can't be asked.
    static func run(
        target: String?, links: [SignInLink], lastReport: () -> SeatsReport?, clock: any RefreshClock,
        channel: any SeatsChannel
    ) async -> Output {
        var request = SeatsRequest.state
        var unread: String?
        if let target {
            guard let link = links.first(where: { $0.accountID == target }) else {
                let known = links.map(\.accountID).joined(separator: ", ")
                return Output(data: Data(), code: ExitCode.badArguments,
                              message: "no Claude or ChatGPT account \(target)" + (known.isEmpty ? "" : "; accounts: \(known)"))
            }
            if let key = link.key {
                request = .useEverywhere(link.kind, key)
            } else {
                unread = "CrossBar hasn't read \(target) yet, so it doesn't know which sign-in it is. Refresh it in CrossBar first."
            }
        }
        let wait: SeatsWait = request == .state ? .read : .compatibleChange
        switch await wait.run(request, clock: clock, channel: channel) {
        case .answered(let reply):
            var switched: (accountID: String, outcome: String)?
            if let target, reply.error == nil, let outcome = reply.outcome {
                switched = (target, outcome == .changed ? "switched" : "alreadyActive")
            }
            let failure = unread ?? reply.error
            return Output(data: encode(links, reply.report.states, switched: switched),
                          code: failure == nil ? ExitCode.printed : ExitCode.changeFailed, message: failure)
        case .appNotRunning:
            return last(links, lastReport(), failure: unread ?? (target == nil ? nil
                    : "CrossBar is not running or did not answer, so nothing was changed. Open CrossBar and try again."))
        case .timedOut:
            return last(links, lastReport(), failure: unread ?? (target == nil ? nil
                    : "CrossBar has not finished the change yet. See CrossBar for how it ends."))
        }
    }

    /// The last state the app saved. Nothing can be changed without the app, so nothing is offered.
    private static func last(_ links: [SignInLink], _ report: SeatsReport?, failure: String?) -> Output {
        let states = (report?.states ?? []).map { state in
            var state = state
            state.ready = state.current
            return state
        }
        return Output(data: encode(links, states, switched: nil),
                      code: failure == nil ? ExitCode.printed : ExitCode.changeFailed, message: failure)
    }

    private static func encode(
        _ links: [SignInLink], _ states: [SeatState], switched: (accountID: String, outcome: String)?
    ) -> Data {
        var accounts: [String: Any] = [:]
        for entry in SignInLinks.entries(links, states: states) {
            accounts[entry.accountID] = ["app": entry.kind.rawValue, "active": entry.active, "switchable": entry.switchable]
        }
        var root: [String: Any] = ["schema": schema, "accounts": accounts]
        let apps = Set(links.flatMap(\.kind.apps))
        var problems: [String: String] = [:]
        for state in states where apps.contains(state.app) {
            if let name = problemKey(state.app), let problem = state.problem { problems[name] = problem }
        }
        if !problems.isEmpty { root["problems"] = problems }
        if let switched { root["switched"] = ["account": switched.accountID, "outcome": switched.outcome] }
        return (try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
    }

    /// The names the first version of this output gave the apps. It never had Antigravity.
    private static func problemKey(_ app: SeatApp) -> String? {
        switch app {
        case .claudeCode: "claude"
        case .claudeApp: "claudeDesktop"
        case .codex: "codex"
        case .antigravity: nil
        }
    }
}
