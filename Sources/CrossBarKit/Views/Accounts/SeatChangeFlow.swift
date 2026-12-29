import CrossBarSeats
import Foundation
import Observation

/// What choosing an account does: a change that quits an app is confirmed once, everything else goes ahead.
@MainActor
@Observable
final class SeatChangeFlow {
    var question: SeatChangeQuestion?

    /// The store keeps a failure for the app's row.
    func choose(_ choice: SeatChoice, for app: SeatApp, in seats: SeatStore) async {
        guard choice.action != .none, !seats.isBusy else { return }
        let isSignIn = choice.action == .signIn
        let plan = await seats.plan(app, to: choice.key)
        // A change that is refused goes on too: it changes nothing and leaves the reason under the app. An
        // account with no saved sign-in is always refused, which says nothing about signing in to it.
        if plan.effect == .restartsApp, isSignIn || plan.canChange {
            question = SeatChangeQuestion(
                app: app, account: choice.key, isSignIn: isSignIn, sessions: plan.runningSessions, email: choice.email)
        } else if isSignIn {
            try? await seats.beginSignIn(app, choice.key, email: choice.email, ending: .none)
        } else {
            await seats.change(app, to: choice.key, ending: .none)
        }
    }

    func confirm(_ question: SeatChangeQuestion, in seats: SeatStore) async {
        self.question = nil
        if question.isSignIn {
            try? await seats.beginSignIn(question.app, question.account, email: question.email, ending: .upTo(question.sessions))
        } else {
            await seats.change(question.app, to: question.account, ending: .upTo(question.sessions))
        }
    }
}
