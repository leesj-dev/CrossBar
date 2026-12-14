import CrossBarKit
import CrossBarSwitch
import Foundation

/// `crossbar switch [account]`: print which Claude and ChatGPT account Claude Code, the Claude app and Codex
/// are signed in to on this Mac, or first switch every app of the named account's kind to it, then print it. It goes through the
/// same `SignInSwitcher` and `SignInLinks` as the app's menu.
enum SwitchCommand {
    static let schema = "crossbar.switch.v1"
    /// The switch was refused or failed; the state after it is still printed.
    static let switchFailed: Int32 = 7

    struct Output {
        var data: Data
        var code: Int32
        var message: String?
    }

    struct Engine {
        var status: (SignInApp) -> SignInStatus
        var switchTo: (SignInKind, String) async throws -> SwitchOutcome

        static func live(_ switcher: SignInSwitcher) -> Engine {
            Engine(status: switcher.status, switchTo: { try await switcher.switchAccount($0, identity: $1) })
        }
    }

    static func run(target: String?, links: [SignInLink], engine: Engine) async -> Output {
        var switched: (accountID: String, outcome: SwitchOutcome)?
        var failure: String?
        if let target {
            guard let link = links.first(where: { $0.accountID == target }) else {
                let known = links.map(\.accountID).joined(separator: ", ")
                return Output(data: Data(), code: ExitCode.badArguments,
                              message: "no Claude or ChatGPT account \(target)" + (known.isEmpty ? "" : "; accounts: \(known)"))
            }
            if let identity = link.identity {
                do {
                    switched = (target, try await engine.switchTo(link.kind, identity))
                } catch {
                    failure = error.localizedDescription
                }
            } else {
                failure = "CrossBar hasn't read \(target) yet, so it doesn't know which sign-in it is. Refresh it in CrossBar first."
            }
        }
        let apps = SignInApp.allCases.filter { app in links.contains { $0.kind == app.kind } }
        let statuses = Dictionary(uniqueKeysWithValues: apps.map { ($0, engine.status($0)) })
        let data = encode(SignInLinks.entries(links, statuses: statuses), statuses: statuses, switched: switched)
        return Output(data: data, code: failure == nil ? ExitCode.printed : switchFailed, message: failure)
    }

    static func encode(
        _ entries: [SignInEntry], statuses: [SignInApp: SignInStatus], switched: (accountID: String, outcome: SwitchOutcome)?
    ) -> Data {
        var accounts: [String: Any] = [:]
        for entry in entries {
            accounts[entry.accountID] = ["app": entry.kind.rawValue, "active": entry.active, "switchable": entry.switchable]
        }
        var root: [String: Any] = ["schema": schema, "accounts": accounts]
        let problems = statuses.compactMapValues(\.problem)
        if !problems.isEmpty {
            root["problems"] = Dictionary(uniqueKeysWithValues: problems.map { ($0.key.rawValue, $0.value) })
        }
        if let switched {
            root["switched"] = ["account": switched.accountID, "outcome": switched.outcome.rawValue]
        }
        return (try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
    }
}
