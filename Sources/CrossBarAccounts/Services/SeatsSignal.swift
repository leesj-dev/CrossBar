import CrossBarSeats
import Foundation

/// Every app's sign-in at one moment. The app saves the last one in its settings, where the command line tool
/// finds it while the app is closed. It names accounts by key only.
package struct SeatsReport: Codable, Equatable, Sendable {
    package var savedAt: Date
    package var states: [SeatState]

    package init(savedAt: Date, states: [SeatState]) {
        self.savedAt = savedAt
        // A problem quotes other programs' words now and then, so an address in one is taken out here.
        self.states = states.map { state in
            var state = state
            state.problem = state.problem.map(Self.withoutAddresses)
            return state
        }
    }

    static let storageKey = "crossbar.seats.v1"

    package static func published(in defaults: UserDefaults) -> SeatsReport? {
        defaults.data(forKey: storageKey).flatMap { try? JSONDecoder().decode(SeatsReport.self, from: $0) }
    }

    package func publish(in defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    package static func withoutAddresses(_ text: String) -> String {
        text.replacing(/[^\s@<>()"']+@[^\s@<>()"']+/, with: "an account")
    }
}

/// What the command line tool can ask of the running app.
package enum SeatsRequest: Equatable, Sendable {
    /// Read every app's sign-in now.
    case state
    /// Change one app. A change that would end running Code sessions needs `endsSessions`.
    case use(SeatApp, AccountKey, endsSessions: Bool)
    /// `crossbar switch`: change every app of the kind that has a saved sign-in for the account.
    case useEverywhere(SignInKind, AccountKey)
}

package struct SeatsReply: Codable, Equatable, Sendable {
    package enum Outcome: String, Codable, Sendable {
        case alreadyActive
        case changed
    }

    /// The state after the request.
    package var report: SeatsReport
    /// Nil when nothing was asked to change, or when the change failed.
    package var outcome: Outcome?
    /// Why a change was refused or failed.
    package var error: String?

    package init(report: SeatsReport, outcome: Outcome? = nil, error: String? = nil) {
        self.report = report
        self.outcome = outcome
        self.error = error.map(SeatsReport.withoutAddresses)
    }
}

/// How `crossbar accounts` and `crossbar switch` ask the running app, in the way `LimitsRefreshSignal` does it
/// for `crossbar refresh`: a request with a fresh id, then the replies `accepted` at once and `finished` with
/// the state. Every process on the Mac can see these notifications, so they name accounts by key and carry no
/// email address and no credential.
package enum SeatsSignal {
    /// How long the app gets to say it took a request. The command has given up on one that arrives later, so
    /// the app must not act on it anymore.
    package static let answerTimeout: TimeInterval = 5

    package enum Answer: Equatable, Sendable {
        case accepted
        case finished(SeatsReply)
    }

    package static func requestName(bundleIdentifier: String) -> Notification.Name {
        Notification.Name("\(bundleIdentifier).seats.request")
    }

    package static func replyName(bundleIdentifier: String) -> Notification.Name {
        Notification.Name("\(bundleIdentifier).seats.reply")
    }

    // MARK: Requests

    package static func userInfo(_ request: SeatsRequest, sentAt: Date) -> [String: Any] {
        var info: [String: Any] = ["sentAt": sentAt.timeIntervalSince1970]
        switch request {
        case .state:
            info["request"] = "state"
        case .use(let app, let account, let endsSessions):
            info["request"] = "use"
            info["app"] = app.rawValue
            info["account"] = account.rawValue
            info["endsSessions"] = endsSessions
        case .useEverywhere(let kind, let account):
            info["request"] = "useEverywhere"
            info["kind"] = kind.rawValue
            info["account"] = account.rawValue
        }
        return info
    }

    /// Nil when it asks for nothing the app knows, asks an app to take another provider's account, or was
    /// sent too long ago.
    package static func request(in userInfo: [AnyHashable: Any]?, now: Date) -> SeatsRequest? {
        guard let userInfo, let sentAt = userInfo["sentAt"] as? TimeInterval,
              abs(now.timeIntervalSince1970 - sentAt) < answerTimeout else { return nil }
        let account = (userInfo["account"] as? String).map(AccountKey.init(rawValue:))
        switch userInfo["request"] as? String {
        case "state":
            return .state
        case "use":
            guard let app = (userInfo["app"] as? String).flatMap(SeatApp.init(rawValue:)), let account,
                  account.provider == app.provider else { return nil }
            return .use(app, account, endsSessions: userInfo["endsSessions"] as? Bool ?? false)
        case "useEverywhere":
            guard let kind = (userInfo["kind"] as? String).flatMap(SignInKind.init(rawValue:)), let account,
                  account.provider == kind.rawValue else { return nil }
            return .useEverywhere(kind, account)
        default:
            return nil
        }
    }

    // MARK: Replies

    package static func userInfo(_ answer: Answer) -> [String: String] {
        switch answer {
        case .accepted:
            ["state": "accepted"]
        case .finished(let reply):
            ["state": "finished", "reply": (try? JSONEncoder().encode(reply)).map { String(decoding: $0, as: UTF8.self) } ?? ""]
        }
    }

    package static func answer(in userInfo: [AnyHashable: Any]?) -> Answer? {
        switch userInfo?["state"] as? String {
        case "accepted":
            .accepted
        case "finished":
            (userInfo?["reply"] as? String)
                .flatMap { try? JSONDecoder().decode(SeatsReply.self, from: Data($0.utf8)) }
                .map(Answer.finished)
        default:
            nil
        }
    }
}
