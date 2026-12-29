import CrossBarSystem
import Foundation
import os

/// One saved sign-in: the bytes an app wrote to sign in as one account, kept so CrossBar can put them back.
struct SavedSignIn: Codable, Equatable, Sendable {
    var identity: String
    var savedAt: Date
    var lastUsedAt: Date?
    /// When `payload` was read from the app. Copies saved before this field existed carry none.
    var capturedAt: Date?
    /// Claude Code: a JSON object with `claudeAiOauth` and `oauthAccount`. The Claude app: its sign-in
    /// settings and claude.ai cookies, still encrypted with the app's key. Codex: `auth.json` byte for byte.
    /// Antigravity: the value of its Keychain item.
    var payload: Data

    /// When the app is known to have held this sign-in.
    var seenAt: Date { capturedAt ?? savedAt }
}

/// What can be told about a saved copy without opening it. It holds no secret and no email address, so the
/// Keychain keeps it as an attribute, which macOS lets CrossBar read without asking.
struct SavedNote: Codable, Equatable, Sendable {
    /// SHA-256 of the payload, so an unchanged sign-in isn't written again.
    var digest: String
    var savedAt: Date
    var lastUsedAt: Date?
    var marks = SavedMarks()
}

/// What an adapter needs to recognize one of its copies without opening it.
struct SavedMarks: Codable, Equatable, Sendable {
    /// SHA-256 of what no two accounts share (see `SeatApp.session`). `save` fills it in.
    var session: String?
    /// A digest of the other sign-in state the copy goes with.
    var surroundings: String?
    /// The app's own tag for the account.
    var scope: String?
    /// Codex: the app was signed in with this copy when CrossBar last saved it, and CrossBar hasn't replaced it
    /// since. An account that still has the mark while the app uses another one, or none, left without CrossBar.
    var wasCurrent: Bool?
    /// The server no longer accepts this very sign-in.
    var isRefused: Bool?

    /// Adds the session, and what the server said about this very payload: saving it again doesn't make it work.
    fileprivate func completed(for payload: Data, of app: SeatApp, over existing: SavedNote?) -> SavedMarks {
        var marks = self
        marks.session = app.session(in: payload)
        if existing?.digest == sha256Hex(payload) { marks.isRefused = existing?.marks.isRefused }
        return marks
    }
}

/// Where the copies of one or more apps are kept, one per account.
protocol SavedSignInStore: Sendable {
    func notes(_ app: SeatApp) throws -> [AccountKey: SavedNote]
    func load(_ app: SeatApp, _ key: AccountKey) throws -> SavedSignIn?
    /// Every account's copy, read in one pass.
    func copies(_ app: SeatApp) throws -> [SavedSignIn]
    /// Replaces the account's copy.
    func write(_ copy: SavedSignIn, _ app: SeatApp, marks: SavedMarks) throws
    func forget(_ app: SeatApp, _ key: AccountKey) throws
}

extension SeatApp {
    /// SHA-256 of the session cookie or the refresh token in a sign-in. It belongs to one sign-in of one account.
    func session(in payload: Data) -> String? {
        switch self {
        case .claudeApp: (try? JSONDecoder().decode(ClaudeAppLogin.self, from: payload))?.session
        case .claudeCode: ClaudeCodeLogin.parts(of: payload)?.refreshToken.map { sha256Hex(Data($0.utf8)) }
        case .codex: (try? CodexAuth.parse(payload))?.refreshToken.map { sha256Hex(Data($0.utf8)) }
        case .antigravity: AntigravityLogin(payload)?.session
        }
    }
}

extension SavedSignInStore {
    /// Throws when a sign-in is made of two accounts' parts, as a change that stopped halfway leaves it. Every
    /// save goes through here, because such a copy would replace the only good one the account has.
    func requireOneAccount(_ app: SeatApp, identity: String, payload: Data) throws {
        if app == .claudeCode, ClaudeCodeLogin.parts(of: payload)?.namesOneAccount == false { throw ClaudeCodeLogin.twoAccounts }
        guard let session = app.session(in: payload) else { return }
        for (key, note) in try notes(app) where key != app.key(identity) && note.marks.session == session {
            // One session of the Claude app serves every organization of its account.
            if app == .claudeApp, let other = try load(app, key)?.identity,
               other.prefix(while: { $0 != "/" }) == identity.prefix(while: { $0 != "/" }) { continue }
            throw SeatError("The current sign-in belongs to a different account. Sign in to \(app.displayName) again.")
        }
    }

    /// Keeps the first time it was saved and the last time it was changed to.
    func save(_ app: SeatApp, identity: String, payload: Data, marks: SavedMarks = SavedMarks(), now: Date) throws {
        try requireOneAccount(app, identity: identity, payload: payload)
        let existing = try notes(app)[app.key(identity)]
        let marks = marks.completed(for: payload, of: app, over: existing)
        guard existing?.digest != sha256Hex(payload) || existing?.marks != marks else { return }
        try write(
            SavedSignIn(
                identity: identity, savedAt: existing?.savedAt ?? now, lastUsedAt: existing?.lastUsedAt,
                capturedAt: now, payload: payload),
            app, marks: marks)
    }

    /// Saves a sign-in that is about to be replaced, and opens the copy again to be sure it is there.
    func saveOutgoing(
        _ app: SeatApp, identity: String, payload: Data, marks: SavedMarks = SavedMarks(), now: Date
    ) throws {
        // What it says needs no word about saving.
        try requireOneAccount(app, identity: identity, payload: payload)
        do {
            try save(app, identity: identity, payload: payload, marks: marks, now: now)
            if (try? load(app, app.key(identity)))??.payload != payload {
                // The note says it is there already, but the copy is damaged.
                let marks = try marks.completed(for: payload, of: app, over: notes(app)[app.key(identity)])
                try write(SavedSignIn(identity: identity, savedAt: now, capturedAt: now, payload: payload), app, marks: marks)
            }
            guard let copy = try load(app, app.key(identity)), copy.payload == payload,
                  app.key(copy.identity) == app.key(identity) else {
                throw SeatError("The saved copy couldn't be verified.")
            }
        } catch {
            throw SeatError("The current sign-in couldn't be saved. \(reason(error))")
        }
    }

    /// The bookkeeping of a change that is already done, so a failure here doesn't undo it.
    func markUsed(_ copy: SavedSignIn, _ app: SeatApp, marks: SavedMarks = SavedMarks(), now: Date) {
        var (copy, marks) = (copy, marks)
        copy.lastUsedAt = now
        marks.session = app.session(in: copy.payload)
        try? write(copy, app, marks: marks)
    }

    func ready(_ app: SeatApp) throws -> Set<AccountKey> { Set(try notes(app).keys) }

    func copies(_ app: SeatApp) throws -> [SavedSignIn] { try notes(app).keys.compactMap { try load(app, $0) } }
}

/// One private file per account under `<root>/<folder>/`, in the format earlier versions of CrossBar wrote.
/// A file is named after a digest of its identity, which can hold an email address. The Claude app's copies
/// stay here: they are encrypted with the app's own key.
struct FileSignInStore: SavedSignInStore {
    let root: URL

    /// The folder names earlier versions used.
    static func folderName(_ app: SeatApp) -> String {
        switch app {
        case .claudeApp: "claudeDesktop"
        case .claudeCode: "claude"
        case .codex, .antigravity: app.rawValue
        }
    }

    private func folder(_ app: SeatApp) -> URL {
        root.appendingPathComponent(Self.folderName(app), isDirectory: true)
    }

    /// Every file with the copy in it, or nil in its place when it can't be read.
    func files(_ app: SeatApp) -> [(url: URL, copy: SavedSignIn?)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder(app).path)) ?? []
        return names.filter { $0.hasSuffix(".json") }.sorted().map { name in
            let url = folder(app).appendingPathComponent(name)
            return (url, (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(SavedSignIn.self, from: $0) })
        }
    }

    func copies(_ app: SeatApp) -> [SavedSignIn] { files(app).compactMap(\.copy) }

    func notes(_ app: SeatApp) -> [AccountKey: SavedNote] {
        Dictionary(copies(app).map { copy in
            (app.key(copy.identity),
             SavedNote(digest: sha256Hex(copy.payload), savedAt: copy.savedAt, lastUsedAt: copy.lastUsedAt,
                       marks: SavedMarks(session: app.session(in: copy.payload))))
        }, uniquingKeysWith: { first, _ in first })
    }

    func load(_ app: SeatApp, _ key: AccountKey) -> SavedSignIn? {
        copies(app).first { app.key($0.identity) == key }
    }

    func write(_ copy: SavedSignIn, _ app: SeatApp, marks: SavedMarks) throws {
        let name = "\(sha256Hex(Data(copy.identity.utf8)).prefix(32)).json"
        let url = folder(app).appendingPathComponent(name)
        // The app's own sign-in may be replaced next.
        try writePrivate(JSONEncoder().encode(copy), to: url, flushed: true)
    }

    func forget(_ app: SeatApp, _ key: AccountKey) throws {
        for file in files(app) where file.copy.map({ app.key($0.identity) }) == key {
            try FileManager.default.removeItem(at: file.url)
        }
    }
}

/// The items of CrossBar's own Keychain service, each with a note that can be read without opening it.
protocol PrivateItems: Sendable {
    func notes() throws -> [String: Data]
    func load(_ account: String) throws -> Data?
    func save(_ data: Data, note: Data, account: String) throws
    func delete(_ account: String) throws
}

/// The copies of Claude Code, Codex and Antigravity, whose tokens an app keeps in the Keychain or in a file
/// that is plain text. An item is named `<app>|<account key>`, which shows no email address.
struct KeychainSignInStore: SavedSignInStore {
    /// One service for the development and the released app: they change the same sign-ins.
    static let service = "io.github.leesj-dev.crossbar.saved-sign-ins"

    let items: any PrivateItems

    private func account(_ app: SeatApp, _ key: AccountKey) -> String { "\(app.rawValue)|\(key.rawValue)" }

    func notes(_ app: SeatApp) throws -> [AccountKey: SavedNote] {
        let prefix = "\(app.rawValue)|"
        var notes: [AccountKey: SavedNote] = [:]
        for (account, data) in try items.notes() where account.hasPrefix(prefix) {
            guard let note = try? JSONDecoder().decode(SavedNote.self, from: data) else { continue }
            notes[AccountKey(rawValue: String(account.dropFirst(prefix.count)))] = note
        }
        return notes
    }

    func load(_ app: SeatApp, _ key: AccountKey) throws -> SavedSignIn? {
        guard let data = try items.load(account(app, key)) else { return nil }
        guard let copy = try? JSONDecoder().decode(SavedSignIn.self, from: data), app.key(copy.identity) == key else {
            throw SeatError.damagedCopy
        }
        return copy
    }

    func write(_ copy: SavedSignIn, _ app: SeatApp, marks: SavedMarks) throws {
        let note = SavedNote(
            digest: sha256Hex(copy.payload), savedAt: copy.savedAt, lastUsedAt: copy.lastUsedAt, marks: marks)
        let encoder = JSONEncoder()
        try items.save(encoder.encode(copy), note: encoder.encode(note), account: account(app, app.key(copy.identity)))
    }

    func forget(_ app: SeatApp, _ key: AccountKey) throws { try items.delete(account(app, key)) }
}

/// Copies that live and die with the process, for tests.
final class MemorySignInStore: SavedSignInStore {
    private struct Name: Hashable {
        var app: SeatApp
        var key: AccountKey
    }

    private let copies = OSAllocatedUnfairLock<[Name: (copy: SavedSignIn, marks: SavedMarks)]>(initialState: [:])

    func notes(_ app: SeatApp) -> [AccountKey: SavedNote] {
        copies.withLock { copies in
            var notes: [AccountKey: SavedNote] = [:]
            for (name, saved) in copies where name.app == app {
                notes[name.key] = SavedNote(
                    digest: sha256Hex(saved.copy.payload), savedAt: saved.copy.savedAt,
                    lastUsedAt: saved.copy.lastUsedAt, marks: saved.marks)
            }
            return notes
        }
    }

    func load(_ app: SeatApp, _ key: AccountKey) -> SavedSignIn? {
        copies.withLock { $0[Name(app: app, key: key)]?.copy }
    }

    func write(_ copy: SavedSignIn, _ app: SeatApp, marks: SavedMarks) {
        copies.withLock { $0[Name(app: app, key: app.key(copy.identity))] = (copy, marks) }
    }

    func forget(_ app: SeatApp, _ key: AccountKey) {
        copies.withLock { $0[Name(app: app, key: key)] = nil }
    }
}
