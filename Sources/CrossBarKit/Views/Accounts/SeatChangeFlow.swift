import CrossBarSeats
import Foundation
import Observation

/// What choosing an account does: a change that quits an app is confirmed once, everything else goes ahead.
@MainActor
@Observable
final class SeatChangeFlow {
    struct Question: Equatable {
        let app: SeatApp
        let account: AccountKey
        let isSignIn: Bool
        /// The Code sessions that end with the app.
        let sessions: Int
        var email: String?

        /// The browser comes first, and the app quits only once somebody has signed in there.
        private var startsInBrowser: Bool { isSignIn && app.signsInWithBrowser }

        var confirm: String { startsInBrowser ? "Sign In" : "Quit and Reopen" }

        func title(_ account: String) -> String {
            isSignIn ? "Sign in to \(account) in \(app.displayName)?" : "Change \(app.displayName) to \(account)?"
        }

        var message: String {
            if startsInBrowser {
                return "You’ll sign in using your browser. \(app.displayName) will then quit and reopen, and any running tasks will stop."
            }
            var sentences = ["\(app.displayName) will quit and reopen\(isSignIn ? " on its sign-in screen" : "")."]
            if sessions > 0 {
                sentences.append(sessions == 1 ? "1 Code session in it will stop." : "\(sessions) Code sessions in it will stop.")
            } else if app != .claudeApp {
                // Only the Claude app's sessions can be counted.
                sentences.append("Tasks running in it will stop.")
            }
            return sentences.joined(separator: " ")
        }
    }

    var question: Question?

    /// The store keeps a failure for the app's row.
    func choose(_ choice: SeatChoice, for app: SeatApp, in seats: SeatStore) async {
        guard choice.action != .none, !seats.isBusy else { return }
        let isSignIn = choice.action == .signIn
        let plan = await seats.plan(app, to: choice.key)
        // A change that is refused goes on too: it changes nothing and leaves the reason under the app. An
        // account with no saved sign-in is always refused, which says nothing about signing in to it.
        if plan.effect == .restartsApp, isSignIn || plan.canChange {
            question = Question(
                app: app, account: choice.key, isSignIn: isSignIn, sessions: plan.runningSessions, email: choice.email)
        } else if isSignIn {
            try? await seats.beginSignIn(app, choice.key, email: choice.email)
        } else {
            await seats.change(app, to: choice.key)
        }
    }

    func confirm(_ question: Question, in seats: SeatStore) async {
        self.question = nil
        if question.isSignIn {
            try? await seats.beginSignIn(question.app, question.account, email: question.email, mayQuit: true)
        } else {
            await seats.change(question.app, to: question.account)
        }
    }
}
