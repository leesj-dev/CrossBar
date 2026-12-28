import Foundation

/// One account of one provider, the same on every Mac: `<provider>:` and the first 16 hex digits of the
/// SHA-256 of its lowercased identity. The identity can hold an email address, so only
/// `CrossBarSeats` makes a key from one, and only the key leaves it.
public struct AccountKey: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }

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
        case .claudeApp: "Claude Desktop"
        case .claudeCode: "Claude CLI"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        }
    }

    /// The provider kind of the accounts that sign in to the app, as account keys and card ids spell it.
    public var provider: String {
        switch self {
        case .claudeApp, .claudeCode: "claude"
        case .codex: "codex"
        case .antigravity: "antigravity"
        }
    }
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

extension SeatState {
    private enum CodingKeys: String, CodingKey { case app, presence, current, ready, ended, effect, problem }

    /// The accounts in order, so that the same state is always written the same.
    public func encode(to encoder: any Encoder) throws {
        func ordered(_ keys: Set<AccountKey>) -> [AccountKey] { keys.sorted { $0.rawValue < $1.rawValue } }
        var state = encoder.container(keyedBy: CodingKeys.self)
        try state.encode(app, forKey: .app)
        try state.encode(presence, forKey: .presence)
        try state.encode(ordered(current), forKey: .current)
        try state.encode(ordered(ready), forKey: .ready)
        try state.encodeIfPresent(ended.map(ordered), forKey: .ended)
        try state.encode(effect, forKey: .effect)
        try state.encodeIfPresent(problem, forKey: .problem)
    }
}
