import CrossBarSeats
import Foundation

struct SeatChangeQuestion: Equatable {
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
            return "After you sign in, \(app.displayName) will quit and reopen. Tasks running in it will stop."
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
