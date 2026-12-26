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

        static let confirm = "Quit and Reopen"

        func title(_ account: String) -> String {
            isSignIn ? "Sign in to \(account) in \(app.displayName)?" : "Change \(app.displayName) to \(account)?"
        }

        var message: String {
            var sentences = ["\(app.displayName) will quit and reopen\(isSignIn ? " on its sign-in screen" : "")."]
            if sessions > 0 {
                sentences.append(sessions == 1 ? "1 Code session running in it will stop." : "\(sessions) Code sessions running in it will stop.")
            } else if app != .claudeApp {
                // Only the Claude app's sessions can be counted.
                sentences.append("Tasks running in it will stop.")
            }
            if isSignIn { sentences.append("CrossBar keeps the current account’s sign-in, so you can change back.") }
            return sentences.joined(separator: " ")
        }
    }

    var question: Question?

    func choose(_ choice: SeatChoice, for app: SeatApp, in seats: SeatStore) async {
        guard choice.action != .none, !seats.isBusy else { return }
        let isSignIn = choice.action == .signIn
        let plan = await seats.plan(app, to: choice.key)
        // A change that is refused goes on too: it changes nothing and leaves the reason under the app. An
        // account with no saved sign-in is always refused, which says nothing about signing in to it.
        if plan.effect == .restartsApp, isSignIn || plan.canChange {
            question = Question(app: app, account: choice.key, isSignIn: isSignIn, sessions: plan.runningSessions)
        } else {
            await go(app, choice.key, isSignIn: isSignIn, in: seats)
        }
    }

    func confirm(_ question: Question, in seats: SeatStore) async {
        self.question = nil
        await go(question.app, question.account, isSignIn: question.isSignIn, in: seats)
    }

    /// The store keeps a failure for the app's row.
    private func go(_ app: SeatApp, _ account: AccountKey, isSignIn: Bool, in seats: SeatStore) async {
        if isSignIn {
            _ = try? await seats.beginSignIn(app, account)
        } else {
            await seats.change(app, to: account)
        }
    }
}
