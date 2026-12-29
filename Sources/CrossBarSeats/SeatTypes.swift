@_exported import CrossBarMessages
import CrossBarSystem
import Foundation

extension AccountKey {
    /// `provider` is the raw value of the account's provider kind. `identity` is what CrossBar already keeps
    /// for the account: `accountUuid/organizationUuid` for Claude, `chatgpt_account_id/email` for ChatGPT and
    /// the email address for Antigravity.
    public init(provider: String, identity: String) {
        self.init(rawValue: "\(provider):\(sha256Hex(Data(identity.lowercased().utf8)).prefix(16))")
    }
}

extension SeatApp {
    public func key(_ identity: String) -> AccountKey { AccountKey(provider: provider, identity: identity) }

    /// Whether its command line program can sign in through the browser. The others open on a screen of their own.
    public var signsInWithBrowser: Bool { self == .claudeCode || self == .codex }
}

/// What a change would do, and why it can't be done now.
public struct ChangePlan: Codable, Equatable, Sendable {
    public var app: SeatApp
    public var account: AccountKey
    public var effect: SeatEffect
    /// The account is already in use, so there is nothing to change.
    public var isCurrent: Bool
    /// Nil when the change can go ahead.
    public var refusal: String?
    /// The running sessions the change would end.
    public var runningSessions: Int

    public init(
        app: SeatApp, account: AccountKey, effect: SeatEffect, isCurrent: Bool = false, refusal: String? = nil,
        runningSessions: Int = 0
    ) {
        self.app = app
        self.account = account
        self.effect = effect
        self.isCurrent = isCurrent
        self.refusal = refusal
        self.runningSessions = runningSessions
    }

    public var canChange: Bool { refusal == nil && !isCurrent }
}

/// A failure with a sentence the user can read.
public struct SeatError: LocalizedError, Equatable, Sendable {
    public let message: String
    /// The app was changed and its previous sign-in could not be put back.
    public let leftChanged: Bool
    /// What went wrong, when `message` only says what to do about it. For the log.
    public let cause: String?

    public init(_ message: String, leftChanged: Bool = false, cause: String? = nil) {
        self.message = message
        self.leftChanged = leftChanged
        self.cause = cause
    }

    public var errorDescription: String? { message }
}

public enum SessionLimit: Equatable, Sendable {
    /// No permission to quit, even with zero sessions.
    case none
    case upTo(Int)

    func check(_ plan: ChangePlan) throws {
        guard plan.effect == .restartsApp else { return }
        guard case .upTo(let count) = self, plan.runningSessions <= count else { throw SessionsRunning(plan: plan) }
    }
}

/// Quitting the app or ending this many sessions was not confirmed.
public struct SessionsRunning: LocalizedError, Equatable {
    public let plan: ChangePlan
    public var errorDescription: String? {
        if plan.runningSessions == 0 { return "\(plan.app.displayName) was opened in the meantime. Try again." }
        return "More Code sessions are running in \(plan.app.displayName). Try again."
    }
}

/// Reads and changes the account of one app. `SeatController` is the only caller: it holds the change lock
/// around everything that writes.
public protocol SeatAdapter: Sendable {
    var app: SeatApp { get }
    /// Only reads.
    func inspect() async -> SeatState
    /// Saves the current sign-in, so tokens the app renewed reach the copy a later change puts back.
    func capture() async throws
    /// Finishes or undoes a change that was cut short, from the saved copies. It quits and opens no app, and
    /// replaces nothing CrossBar has no copy of. Throws while the app's sign-in stays in doubt.
    func recover(_ change: UnfinishedChange) async throws
    /// What a change would do, and why it can't be done now. Only reads.
    func plan(_ account: AccountKey) async -> ChangePlan
    func change(to account: AccountKey, ending limit: SessionLimit) async throws -> SeatState
    /// The address of an account the app has or CrossBar has a copy for, when its sign-in names one. For the
    /// screen only: it must not reach a report, the settings or a log. Only reads.
    func address(of account: AccountKey) async -> String?

    /// Apps that sign in on a screen of their own
    /// Opens the app signed out, with its sign-in saved first: the app's own Log Out would end that one on the
    /// server, and its copy with it.
    func beginSignIn(_ account: AccountKey, ending limit: SessionLimit) async throws

    /// Apps that sign in through the browser
    /// Refuses what `adopt` would refuse, before anybody goes to the browser, and saves the current sign-in.
    func prepareSignIn(_ account: AccountKey) async throws
    /// Puts a new sign-in in place, as a change does. It can be the account's that is in use. Unless `mayQuit`,
    /// it is refused while it would have to quit the app.
    func adopt(_ signIn: NewSignIn, mayQuit: Bool) async throws -> SeatState
}

extension SeatAdapter {
    public func address(of account: AccountKey) async -> String? { nil }
    public func beginSignIn(_ account: AccountKey, ending limit: SessionLimit) async throws { throw app.otherSignIn }
    public func prepareSignIn(_ account: AccountKey) async throws { throw app.otherSignIn }
    public func adopt(_ signIn: NewSignIn, mayQuit: Bool) async throws -> SeatState { throw app.otherSignIn }
}

extension SeatApp {
    fileprivate var otherSignIn: SeatError { SeatError("\(displayName) can't be signed in to this way.") }

    /// A change that was cut short and that CrossBar can't settle by itself, because it has no copy of what is
    /// there now or can't replace it.
    func unsettled() -> SeatError { SeatError("The last account change didn't finish. Sign in to \(displayName) again.") }

    /// A change that failed after it had begun. Once the previous sign-in is back, nothing has changed. If it
    /// can't be put back, what to do about that matters more than what went wrong.
    func failed(_ error: any Error, putBack: Bool) -> SeatError {
        putBack ? SeatError(reason(error)) : SeatError(
            "The previous sign-in couldn't be restored. Sign in to \(displayName) again.", leftChanged: true, cause: reason(error))
    }
}

/// Shown under the app's row, so these don't name the app.
extension SeatError {
    public static let otherChange = SeatError("Another account is being changed. Wait a moment, then try again.")
    static let damagedCopy = SeatError("The saved sign-in is damaged. Sign in again.")
    static let noCopy = SeatError("You haven't signed in to this account.")
    /// A sign-in the server no longer accepts. Its copy is kept, but only signing in again helps.
    static let endedCopy = SeatError("You've been signed out of this account. Sign in again.")

    /// What to do so that CrossBar can settle a change that was cut short.
    static func unfinished(_ todo: String) -> SeatError { SeatError("To finish the last account change, \(todo).") }
}

func reason(_ error: any Error) -> String { error.localizedDescription }
