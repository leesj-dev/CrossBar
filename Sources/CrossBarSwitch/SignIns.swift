import CryptoKit
import Foundation

/// The apps whose sign-in on this Mac CrossBar can switch.
public enum SignInApp: String, Codable, Sendable, CaseIterable {
    /// Claude Code: its Keychain item and the `oauthAccount` entry of its global config.
    case claude
    /// The Claude app, whose Code tab runs Claude Code with the app's own sign-in: its `config.json` and
    /// its claude.ai cookies.
    case claudeDesktop
    /// Codex: `auth.json` in `CODEX_HOME`, shared by the Codex CLI and the Codex desktop app.
    case codex

    public var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .claudeDesktop: "the Claude app"
        case .codex: "Codex"
        }
    }

    public var kind: SignInKind {
        switch self {
        case .claude, .claudeDesktop: .claude
        case .codex: .codex
        }
    }
}

/// The kinds of account a sign-in belongs to. Each raw value is the provider kind of the accounts, as card
/// ids spell it (`claude@1a2b3c4d`). A switch to an account signs in every app of its kind that CrossBar
/// holds a saved sign-in for.
public enum SignInKind: String, Codable, Sendable, CaseIterable {
    case claude
    case codex

    /// In the order a switch goes through them: the quick Keychain write before the app that has to restart.
    public var apps: [SignInApp] {
        switch self {
        case .claude: [.claude, .claudeDesktop]
        case .codex: [.codex]
        }
    }

    /// Where the user signs in to an account once so CrossBar can save it.
    var signInPlaces: String {
        switch self {
        case .claude: "Claude Code or the Claude app"
        case .codex: "Codex"
        }
    }
}

/// A failure with a sentence the user can read.
public struct SwitchError: LocalizedError, Equatable, Sendable {
    public let message: String

    public init(_ message: String) { self.message = message }

    public var errorDescription: String? { message }
}

public enum SwitchOutcome: String, Sendable {
    /// The account was already signed in; nothing was written.
    case alreadyActive
    case switched
}

/// Who is signed in to one app now and which accounts CrossBar can switch it to.
public struct SignInStatus: Equatable, Sendable {
    /// The signed-in account, as CrossBar's accounts name it (see `SignInSwitcher`). Nil when signed out,
    /// or when the sign-in can't be read or names no account.
    public var current: String?
    /// The accounts with a saved sign-in, the current one included.
    public var saved: Set<String>
    /// Why `current` is nil although something is signed in.
    public var problem: String?

    public init(current: String?, saved: Set<String>, problem: String? = nil) {
        self.current = current
        self.saved = saved
        self.problem = problem
    }

    /// Whether `identity` is signed in now.
    public func isActive(_ identity: String?) -> Bool {
        identity != nil && identity == current
    }

    /// Whether CrossBar can sign the app in as `identity`: it has a saved sign-in that isn't the current one.
    public func canSwitch(to identity: String?) -> Bool {
        guard let identity else { return false }
        return identity != current && saved.contains(identity)
    }
}

/// One saved sign-in: the bytes an app wrote to sign in as one account, kept so CrossBar can put them back.
struct SavedSignIn: Codable, Equatable, Sendable {
    var identity: String
    var savedAt: Date
    var lastUsedAt: Date?
    /// When `payload` was read from the app. Copies saved before this field existed carry none.
    var capturedAt: Date?
    /// Claude Code: a JSON object with `claudeAiOauth` and `oauthAccount`. The Claude app: its sign-in
    /// settings and claude.ai cookies, still encrypted with the app's key. Codex: `auth.json` byte for byte.
    var payload: Data
}

/// One private file per account under `<root>/<app>/`. A file is named after a digest of its identity,
/// which can hold an email address. Codex keeps the same tokens in a plain `auth.json`, so a private file
/// keeps a saved sign-in no less safe than the app keeps the signed-in one.
struct SavedSignIns: Sendable {
    let root: URL

    private func folder(_ app: SignInApp) -> URL {
        root.appendingPathComponent(app.rawValue, isDirectory: true)
    }

    private func file(_ app: SignInApp, identity: String) -> URL {
        let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder(app).appendingPathComponent("\(digest.prefix(32)).json")
    }

    func load(_ app: SignInApp, identity: String) -> SavedSignIn? {
        guard let data = try? Data(contentsOf: file(app, identity: identity)),
              let saved = try? JSONDecoder().decode(SavedSignIn.self, from: data),
              saved.identity == identity else { return nil }
        return saved
    }

    func identities(_ app: SignInApp) -> Set<String> { Set(all(app).map(\.identity)) }

    func all(_ app: SignInApp) -> [SavedSignIn] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder(app).path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.compactMap { name in
            guard let data = try? Data(contentsOf: folder(app).appendingPathComponent(name)) else { return nil }
            return try? JSONDecoder().decode(SavedSignIn.self, from: data)
        }
    }

    /// Keeps the first time it was saved and the last time it was switched to.
    func save(_ app: SignInApp, identity: String, payload: Data, now: Date) throws {
        let existing = load(app, identity: identity)
        guard existing?.payload != payload else { return }
        let saved = SavedSignIn(
            identity: identity, savedAt: existing?.savedAt ?? now, lastUsedAt: existing?.lastUsedAt, capturedAt: now,
            payload: payload)
        try writePrivate(JSONEncoder().encode(saved), to: file(app, identity: identity))
    }

    /// Deletes a copy whose session has ended, so CrossBar stops offering to switch to it.
    func forget(_ app: SignInApp, identity: String) throws {
        let url = file(app, identity: identity)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    func markUsed(_ app: SignInApp, identity: String, at date: Date) throws {
        guard var saved = load(app, identity: identity) else { return }
        saved.lastUsedAt = date
        try writePrivate(JSONEncoder().encode(saved), to: file(app, identity: identity))
    }
}

/// An exclusive lock on a file, held by one process at a time, so the app and the command line tool
/// never switch at once.
final class SwitchLock {
    private let descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }

    /// Nil when another process holds it.
    static func acquire(_ url: URL) throws -> SwitchLock? {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw SwitchError("CrossBar could not open its switch lock file.") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return nil
        }
        return SwitchLock(descriptor: descriptor)
    }

    deinit {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}
