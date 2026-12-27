import CryptoKit
import Foundation

/// One account of one provider, the same on every Mac: `<provider>:` and the first 16 hex digits of the
/// SHA-256 of its lowercased identity. The identity can hold an email address, so only the key leaves
/// this module.
public struct AccountKey: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

    /// `provider` is the raw value of the account's provider kind. `identity` is what CrossBar already keeps
    /// for the account: `accountUuid/organizationUuid` for Claude, `chatgpt_account_id/email` for ChatGPT and
    /// the email address for Antigravity.
    public init(provider: String, identity: String) {
        rawValue = "\(provider):\(sha256Hex(Data(identity.lowercased().utf8)).prefix(16))"
    }

    /// An account with no identity, such as an API key's. It stays the same when the key is replaced, and is
    /// never taken for an account on another Mac.
    public static func local(provider: String, mac: UUID, account: UUID) -> AccountKey {
        AccountKey(rawValue: "\(provider):local-\(mac.uuidString.lowercased())-\(account.uuidString.lowercased())")
    }

    public var provider: String { String(rawValue.prefix { $0 != ":" }) }

    /// No sign-in names this account, so it can't be told from the account an app is signed in to.
    public var isLocal: Bool { rawValue.dropFirst(provider.count + 1).hasPrefix("local-") }

    /// What names an account CrossBar has no name for, as in `Account 1a2b3c4d`.
    public var shortName: String { String(rawValue.drop { $0 != ":" }.dropFirst().prefix(8)) }

    public var description: String { rawValue }
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// The apps whose account on this Mac CrossBar can change. Each has its own sign-in, and a change touches
/// exactly one of them.
public enum SeatApp: String, Codable, Sendable, CaseIterable {
    /// The Claude app, whose Code tab runs Claude Code with the app's own sign-in.
    case claudeApp
    /// Claude Code in a terminal and in the VS Code extension, which share one Keychain item.
    case claudeCode
    /// Codex: `auth.json`, shared by the Codex CLI and the desktop app.
    case codex
    /// The Antigravity app and `agy`, which share one Keychain item.
    case antigravity

    public var displayName: String {
        switch self {
        case .claudeApp: "Claude"
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        }
    }

    /// The app's name inside a sentence. "Claude" alone would also mean Claude Code.
    public var inSentence: String { self == .claudeApp ? "the Claude app" : displayName }

    /// The provider kind of the accounts that sign in to the app, as account keys and card ids spell it.
    public var provider: String {
        switch self {
        case .claudeApp, .claudeCode: "claude"
        case .codex: "codex"
        case .antigravity: "antigravity"
        }
    }

    public func key(_ identity: String) -> AccountKey { AccountKey(provider: provider, identity: identity) }

    /// Whether its command line program can sign in through the browser. The others open on a screen of their own.
    public var signsInWithBrowser: Bool { self == .claudeCode || self == .codex }
}

public enum SeatPresence: String, Codable, Sendable {
    case inUse
    /// On this Mac but not used, so the app is hidden until the user asks for it.
    case unused
    case notInstalled
}

/// What happens to the app when its account changes.
public enum SeatEffect: String, Codable, Sendable {
    case opensWindow
    case immediate
    /// The app is quit and opened again, so the change is confirmed first.
    case restartsApp
}

/// One app on this Mac: who is signed in and who it can change to.
public struct SeatState: Codable, Equatable, Sendable {
    public var app: SeatApp
    public var presence: SeatPresence
    /// The accounts in use. Only the Claude app can ever have more than one.
    public var current: Set<AccountKey>
    /// The accounts the app can use without signing in. That includes the current ones, except one whose
    /// sign-in is known to have ended.
    public var ready: Set<AccountKey>
    /// The accounts whose sign-in is known to have ended. Nil for none, as in a report of an earlier version.
    public var ended: Set<AccountKey>?
    public var effect: SeatEffect
    /// Why the state can't be read, or what a failed change left behind.
    public var problem: String?

    public init(
        app: SeatApp, presence: SeatPresence, current: Set<AccountKey> = [], ready: Set<AccountKey> = [],
        ended: Set<AccountKey> = [], effect: SeatEffect, problem: String? = nil
    ) {
        self.app = app
        self.presence = presence
        self.current = current
        self.ready = ready
        self.ended = ended.isEmpty ? nil : ended
        self.effect = effect
        self.problem = problem
    }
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

/// More sessions are running in the app than the user agreed to end. Nothing was changed.
public struct SessionsRunning: Error, Equatable {
    public let plan: ChangePlan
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
    func change(to account: AccountKey) async throws -> SeatState
    /// The address of an account the app has or CrossBar has a copy for, when its sign-in names one. For the
    /// screen only: it must not reach a report, the settings or a log. Only reads.
    func address(of account: AccountKey) async -> String?

    // Apps that sign in on a screen of their own
    /// Opens the app signed out, with its sign-in saved first: the app's own Log Out would end that one on the
    /// server, and its copy with it.
    func beginSignIn(_ account: AccountKey) async throws

    // Apps that sign in through the browser
    /// Refuses what `adopt` would refuse, before anybody goes to the browser, and saves the current sign-in.
    func prepareSignIn(_ account: AccountKey) async throws
    /// Puts a new sign-in in place, as a change does. It can be the account's that is in use. Unless `mayQuit`,
    /// it is refused while it would have to quit the app.
    func adopt(_ signIn: NewSignIn, mayQuit: Bool) async throws -> SeatState
}

extension SeatAdapter {
    public func address(of account: AccountKey) async -> String? { nil }
    public func beginSignIn(_ account: AccountKey) async throws { throw app.otherSignIn }
    public func prepareSignIn(_ account: AccountKey) async throws { throw app.otherSignIn }
    public func adopt(_ signIn: NewSignIn, mayQuit: Bool) async throws -> SeatState { throw app.otherSignIn }
}

extension SeatApp {
    fileprivate var otherSignIn: SeatError { SeatError("\(displayName) can't be signed in to this way.") }

    /// A change that was cut short and that CrossBar can't settle by itself, because it has no copy of what is
    /// there now or can't replace it.
    func unsettled() -> SeatError { SeatError("The last account change didn't finish. Sign in to \(inSentence) again.") }

    /// A change that failed after it had begun. Once the previous sign-in is back, nothing has changed. If it
    /// can't be put back, what to do about that matters more than what went wrong.
    func failed(_ error: any Error, putBack: Bool) -> SeatError {
        putBack ? SeatError(reason(error)) : SeatError(
            "The previous sign-in couldn't be restored. Sign in to \(inSentence) again.", leftChanged: true, cause: reason(error))
    }
}

// Shown under the app's row, so these don't name the app.
extension SeatError {
    static let damagedCopy = SeatError("The saved sign-in is damaged. Sign in again.")
    static let noCopy = SeatError("You haven't signed in to this account.")
    /// A sign-in the server no longer accepts. Its copy is kept, but only signing in again helps.
    static let endedCopy = SeatError("You've been signed out of this account. Sign in again.")

    /// What to do so that CrossBar can settle a change that was cut short.
    static func unfinished(_ todo: String) -> SeatError { SeatError("To finish the last account change, \(todo).") }
}

func reason(_ error: any Error) -> String { error.localizedDescription }
