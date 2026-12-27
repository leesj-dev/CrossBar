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
    public var effect: SeatEffect
    /// Why the state can't be read, or what a failed change left behind.
    public var problem: String?

    public init(
        app: SeatApp, presence: SeatPresence, current: Set<AccountKey> = [], ready: Set<AccountKey> = [],
        effect: SeatEffect, problem: String? = nil
    ) {
        self.app = app
        self.presence = presence
        self.current = current
        self.ready = ready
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

/// How signing in to an account goes on after `beginSignIn`.
public enum SignInStep: Codable, Equatable, Sendable {
    /// The app is open on its sign-in screen.
    case appOpened
    /// CrossBar can't sign in to a terminal program, so the user runs `command`.
    case runCommand(instruction: String, command: String)
}

/// A failure with a sentence the user can read.
public struct SeatError: LocalizedError, Equatable, Sendable {
    public let message: String
    /// The app was changed and its previous sign-in could not be put back.
    public let leftChanged: Bool

    public init(_ message: String, leftChanged: Bool = false) {
        self.message = message
        self.leftChanged = leftChanged
    }

    public var errorDescription: String? { message }
}

/// Reads and changes the account of one app. `SeatController` is the only caller: it holds the change lock
/// around `capture`, `recover`, `change` and `beginSignIn`, which write.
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
    /// Starts signing in to an account, with the current sign-in saved and taken out of the app first: signing
    /// in can end the one it finds on the server, and its copy with it.
    func beginSignIn(_ account: AccountKey) async throws -> SignInStep
}

extension SeatApp {
    func damagedCopy() -> SeatError {
        SeatError("CrossBar's saved \(displayName) sign-in for this account is damaged. Sign in to it in \(inSentence) again.")
    }

    func noCopy() -> String {
        "CrossBar has no saved sign-in for this account in \(inSentence). Sign in to it there once."
    }

    /// A sign-in the server no longer accepts. Its copy is kept, but only signing in again helps.
    func endedCopy() -> SeatError {
        SeatError("The sign-in to this account in \(inSentence) has ended, for example by Log Out. Sign in to it again.")
    }

    /// What to do about a change that was cut short, when CrossBar can't settle it yet.
    func unfinished(_ next: String) -> SeatError {
        SeatError("CrossBar could not finish changing the account in \(inSentence). \(next)")
    }

    /// Nothing here may be replaced, because CrossBar has no copy of it.
    func unfinishedAndUnknown() -> SeatError {
        unfinished("It can't tell which account is signed in now. Sign in to \(inSentence) again.")
    }

    func notSaved(_ error: any Error) -> SeatError {
        SeatError("CrossBar could not save \(inSentence)'s current sign-in, so nothing was changed. \(error.localizedDescription)")
    }
}

func reason(_ error: any Error) -> String { error.localizedDescription }
