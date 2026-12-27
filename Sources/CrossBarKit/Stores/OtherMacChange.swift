import CrossBarLink
import CrossBarSeats

/// An app on another Mac.
struct OtherMacSeat: Hashable, Sendable {
    let mac: String
    let app: SeatApp
}

/// The last change that was asked for here of an app on another Mac, until it is done or the user has read how it
/// ended.
struct OtherMacChange: Equatable, Sendable {
    let id: String
    let account: AccountKey
    var progress: LinkChange

    var isOpen: Bool { progress.isOpen }

    /// What the user has to agree to before the app quits.
    struct Question: Equatable, Sendable {
        let title: String
        let message: String
        let confirm: String
        let sessions: Int
    }

    var question: Question? {
        guard progress.state == .needsConfirmation, let title = progress.title, let message = progress.message,
              let confirm = progress.confirm else { return nil }
        return Question(title: title, message: message, confirm: confirm, sessions: progress.sessions ?? 0)
    }

    var failure: String? {
        switch progress.state {
        case .waiting, .running, .done, .needsConfirmation: nil
        case .failed: progress.message ?? "The account couldn't be changed."
        case .expired: progress.message ?? "That Mac didn't answer, so nothing was changed."
        case .unknown: "That Mac didn't say how this ended. Check which account is in use."
        }
    }
}
