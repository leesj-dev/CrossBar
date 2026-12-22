import Foundation
import SQLite3

/// Where the Claude app keeps its sign-in. Its Code tab runs Claude Code with this sign-in's token, not
/// with Claude Code's own Keychain item.
public struct ClaudeDesktopPaths: Sendable, Equatable {
    /// `config.json`: the encrypted OAuth token cache and the last account it loaded.
    public let config: URL
    /// Chromium's cookie database: the claude.ai session cookies.
    public let cookies: URL
    /// `main.log`: the only place the app names the account and organization it loaded.
    public let log: URL

    public init(config: URL, cookies: URL, log: URL) {
        self.config = config
        self.cookies = cookies
        self.log = log
    }

    public static func standard(home: URL) -> ClaudeDesktopPaths {
        let support = home.appendingPathComponent("Library/Application Support/Claude", isDirectory: true)
        return ClaudeDesktopPaths(
            config: support.appendingPathComponent("config.json"),
            cookies: support.appendingPathComponent("Cookies"),
            log: home.appendingPathComponent("Library/Logs/Claude/main.log"))
    }
}

/// One SQLite value, kept exactly. Integers are strings because cookie timestamps exceed 2^53.
enum CookieValue: Codable, Equatable, Sendable {
    case integer(String), real(String), text(String), blob(Data), null

    private enum Key: String, CodingKey { case i, r, s, b, n }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        if let v = try c.decodeIfPresent(String.self, forKey: .i) { self = .integer(v) }
        else if let v = try c.decodeIfPresent(String.self, forKey: .r) { self = .real(v) }
        else if let v = try c.decodeIfPresent(String.self, forKey: .s) { self = .text(v) }
        else if let v = try c.decodeIfPresent(Data.self, forKey: .b) { self = .blob(v) }
        else { self = .null }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        switch self {
        case .integer(let v): try c.encode(v, forKey: .i)
        case .real(let v): try c.encode(v, forKey: .r)
        case .text(let v): try c.encode(v, forKey: .s)
        case .blob(let v): try c.encode(v, forKey: .b)
        case .null: try c.encode(true, forKey: .n)
        }
    }

    var text: String? { if case .text(let v) = self { return v }; return nil }
}

typealias CookieRow = [String: CookieValue]

/// Everything that signs the Claude app in as one account, still encrypted with the app's own key, so it
/// only works on the Mac it was saved on.
struct ClaudeDesktopLogin: Codable, Equatable, Sendable {
    var config: [String: String]
    var cookieSchema: Int
    var cookies: [CookieRow]

    static let configKeys = ["oauth:tokenCache", "oauth:tokenCacheV2", "lastKnownAccountUuid"]

    var accountID: String? { config["lastKnownAccountUuid"] }
    var hasTokens: Bool { config["oauth:tokenCacheV2"] != nil || config["oauth:tokenCache"] != nil }
    var hasSessionKey: Bool { cookies.contains { $0["name"]?.text == "sessionKey" } }
    /// Only a sign-in with both its tokens and its session cookie reopens signed in.
    var isComplete: Bool { hasTokens && hasSessionKey }

    /// Whether both hold one session of one account in one organization. The app encrypts equal cookies to
    /// equal bytes, so they compare without its key.
    func isSameSession(as other: ClaudeDesktopLogin) -> Bool {
        guard let accountID, accountID == other.accountID else { return false }
        return ["sessionKey", "lastActiveOrg"].allSatisfy { name in
            let value = cookie(name)
            return value != nil && value == other.cookie(name)
        }
    }

    private func cookie(_ name: String) -> CookieValue? {
        cookies.first { $0["name"]?.text == name }?["encrypted_value"]
    }
}

/// Reads the account the Claude app loaded from `main.log`.
enum ClaudeDesktopLog {
    // The app logs this when an account finishes loading its Code sessions.
    private static let pattern = try! NSRegularExpression(
        pattern: #"\[LocalSessionManager\] Initialization succeeded — accountId=([0-9a-f-]{36}), orgId=([0-9a-f-]{36})"#)

    /// `accountId/orgId`, as CrossBar names a Claude account. The last line wins.
    static func identity(in text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = pattern.matches(in: text, range: range).last,
              let account = Range(match.range(at: 1), in: text),
              let org = Range(match.range(at: 2), in: text) else { return nil }
        return "\(text[account])/\(text[org])"
    }

    static func size(of log: URL) -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: log.path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// The app rotates `main.log` to `main1.log` at about 10 MiB.
    static func rotated(_ log: URL) -> URL { log.deletingLastPathComponent().appendingPathComponent("main1.log") }

    /// Only what was written after `offset`, to confirm the account the app loads after it reopens. A log
    /// now smaller than `offset` was rotated meanwhile, so the new log and the rest of `main1.log` are read.
    static func identity(in log: URL, after offset: UInt64) -> String? {
        guard size(of: log) >= offset else {
            return scan(log, from: 0) ?? scan(rotated(log), from: offset)
        }
        return scan(log, from: offset)
    }

    /// Looks at the tail first, then the whole file. Right after a rotation the new log has no line yet,
    /// so the previous log is searched the same way.
    static func currentIdentity(log: URL, tailBytes: UInt64 = 512 * 1024) -> String? {
        latest(in: log, tailBytes: tailBytes) ?? latest(in: rotated(log), tailBytes: tailBytes)
    }

    private static func latest(in log: URL, tailBytes: UInt64) -> String? {
        let size = size(of: log)
        if let tail = scan(log, from: size > tailBytes ? size - tailBytes : 0) { return tail }
        return size > tailBytes ? scan(log, from: 0) : nil
    }

    private static func scan(_ log: URL, from offset: UInt64) -> String? {
        identity(in: text(of: log, from: offset))
    }

    private static func text(of log: URL, from offset: UInt64) -> String {
        guard let handle = try? FileHandle(forReadingFrom: log) else { return "" }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.readToEnd() else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Ended sessions

    /// The app logs this when it lands on claude.ai's logout page: after Log Out (`involuntary=1: no`),
    /// which ends the session on the server, or when the server refused the session (`involuntary=1: yes`).
    /// Either way no saved copy of that session signs in again.
    private static let logoutMarker = "at the logout page"
    private static let startMarker = "] Starting app"
    private static let timestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    /// The last time each account's session ended, read from the log: a logout belongs to the account the
    /// app loaded last. Right after a start the app has loaded no account yet, so a logout there belongs to
    /// no one here; a switch checks that case itself (see `loggedOutSince`).
    static func endedSessions(in text: String) -> [String: Date] {
        var ended: [String: Date] = [:]
        var current: String?
        text.enumerateLines { line, _ in
            if line.contains(startMarker) {
                current = nil
            } else if let loaded = identity(in: line) {
                current = loaded
            } else if line.contains(logoutMarker), let account = current,
                      let date = timestamp.date(from: String(line.prefix(19))) {
                ended[account] = max(ended[account] ?? date, date)
                current = nil
            }
        }
        return ended
    }

    static func endedSessions(log: URL, tailBytes: UInt64 = 4 * 1024 * 1024) -> [String: Date] {
        func tail(_ url: URL) -> String {
            let size = size(of: url)
            return text(of: url, from: size > tailBytes ? size - tailBytes : 0)
        }
        return endedSessions(in: tail(rotated(log)) + tail(log))
    }

    /// Whether the app landed on the logout page after `offset` before it loaded any account.
    static func loggedOutSince(_ offset: UInt64, in log: URL) -> Bool {
        let text = size(of: log) >= offset ? text(of: log, from: offset) : text(of: log, from: 0)
        var loggedOut = false
        text.enumerateLines { line, stop in
            if identity(in: line) != nil {
                stop = true
            } else if line.contains(logoutMarker) {
                loggedOut = true
                stop = true
            }
        }
        return loggedOut
    }
}

private let hostList = "'claude.ai','.claude.ai'"
private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private func formatChanged() -> SwitchError {
    SwitchError("The Claude app changed its cookie format since this account was saved. Sign in to it in the Claude app again.")
}

/// The Claude app's sign-in files: `config.json` and the claude.ai rows of its cookie database.
enum ClaudeDesktopFiles {
    static func read(_ paths: ClaudeDesktopPaths) throws -> ClaudeDesktopLogin {
        let config = try readConfig(paths.config)
        let db = try open(paths.cookies, write: false)
        defer { sqlite3_close(db) }
        let cookies = try query(db, "SELECT * FROM cookies WHERE host_key IN (\(hostList)) ORDER BY host_key, name, path")
        return ClaudeDesktopLogin(
            config: config.compactMapValues { $0 as? String }.filter { ClaudeDesktopLogin.configKeys.contains($0.key) },
            cookieSchema: try schemaVersion(db), cookies: cookies)
    }

    /// Cookies first, then config; a config failure puts `previous`'s cookies back.
    static func write(_ login: ClaudeDesktopLogin, previous: ClaudeDesktopLogin, _ paths: ClaudeDesktopPaths) throws {
        try writeCookies(login, paths)
        do {
            try writeConfig(login.config, paths)
        } catch {
            try? writeCookies(previous, paths)
            throw error
        }
    }

    static func readConfig(_ url: URL) throws -> [String: Any] {
        guard let config = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] else {
            throw SwitchError("The Claude app's settings file could not be read. Nothing was changed.")
        }
        return config
    }

    /// Replaces the claude.ai cookies in one transaction; any failure leaves the table as it was.
    private static func writeCookies(_ login: ClaudeDesktopLogin, _ paths: ClaudeDesktopPaths) throws {
        let db = try open(paths.cookies, write: true)
        defer { sqlite3_close(db) }
        guard try schemaVersion(db) == login.cookieSchema else { throw formatChanged() }
        let columns = Set(try query(db, "PRAGMA table_info(cookies)").compactMap { $0["name"]?.text })
        guard login.cookies.allSatisfy({ Set($0.keys).isSubset(of: columns) }) else { throw formatChanged() }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            throw SwitchError("The Claude app's cookie database is busy. Nothing was changed.")
        }
        var committed = false
        defer { if !committed { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }
        guard sqlite3_exec(db, "DELETE FROM cookies WHERE host_key IN (\(hostList))", nil, nil, nil) == SQLITE_OK else {
            throw SwitchError("The Claude app's sign-in cookies could not be replaced.")
        }
        for row in login.cookies {
            let names = row.keys.sorted()
            let sql = "INSERT INTO cookies (\(names.map { "\"\($0)\"" }.joined(separator: ","))) "
                + "VALUES (\(names.map { _ in "?" }.joined(separator: ",")))"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw SwitchError("The saved sign-in cookies could not be written.")
            }
            defer { sqlite3_finalize(statement) }
            for (index, name) in names.enumerated() {
                let position = Int32(index + 1)
                switch row[name] ?? .null {
                case .integer(let v):
                    guard let number = Int64(v) else { throw formatChanged() }
                    sqlite3_bind_int64(statement, position, number)
                case .real(let v):
                    guard let number = Double(v) else { throw formatChanged() }
                    sqlite3_bind_double(statement, position, number)
                case .text(let v): sqlite3_bind_text(statement, position, v, -1, transient)
                case .blob(let v) where v.isEmpty:
                    // A nil pointer would bind NULL, which a NOT NULL column refuses.
                    sqlite3_bind_zeroblob(statement, position, 0)
                case .blob(let v):
                    _ = v.withUnsafeBytes { sqlite3_bind_blob(statement, position, $0.baseAddress, Int32(v.count), transient) }
                case .null: sqlite3_bind_null(statement, position)
                }
            }
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw SwitchError("The saved sign-in cookies could not be written.")
            }
        }
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
            throw SwitchError("The saved sign-in cookies could not be written.")
        }
        committed = true
    }

    /// Replaces only the sign-in entries; every other setting and the file's permissions are kept.
    private static func writeConfig(_ entries: [String: String], _ paths: ClaudeDesktopPaths) throws {
        var config = try readConfig(paths.config)
        for key in ClaudeDesktopLogin.configKeys { config[key] = entries[key] }
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .withoutEscapingSlashes])
        let mode = (try? FileManager.default.attributesOfItem(atPath: paths.config.path))?[.posixPermissions] as? Int ?? 0o600
        do {
            try replaceAtomically(data, at: paths.config, mode: mode)
        } catch {
            throw SwitchError("The Claude app's settings file could not be replaced.")
        }
    }

    private static func open(_ url: URL, write: Bool) throws -> OpaquePointer {
        var db: OpaquePointer?
        let flags = (write ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY) | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK, let db else {
            if db != nil { sqlite3_close(db) }
            throw SwitchError("The Claude app's cookie database could not be opened. Nothing was changed.")
        }
        sqlite3_busy_timeout(db, 2000)
        return db
    }

    private static func query(_ db: OpaquePointer, _ sql: String) throws -> [CookieRow] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SwitchError("The Claude app's cookie database has an unexpected format.")
        }
        defer { sqlite3_finalize(statement) }
        var rows: [CookieRow] = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            var row: CookieRow = [:]
            for i in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, i))
                switch sqlite3_column_type(statement, i) {
                case SQLITE_INTEGER: row[name] = .integer(String(sqlite3_column_int64(statement, i)))
                case SQLITE_FLOAT: row[name] = .real(String(sqlite3_column_double(statement, i)))
                case SQLITE_TEXT: row[name] = .text(String(cString: sqlite3_column_text(statement, i)))
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, i))
                    row[name] = .blob(count == 0 ? Data() : Data(bytes: sqlite3_column_blob(statement, i), count: count))
                default: row[name] = .null
                }
            }
            rows.append(row)
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else { throw SwitchError("The Claude app's cookie database is busy. Try again.") }
        return rows
    }

    private static func schemaVersion(_ db: OpaquePointer) throws -> Int {
        guard let value = try query(db, "SELECT value FROM meta WHERE key='version'").first?["value"]?.text,
              let version = Int(value) else {
            throw SwitchError("The Claude app's cookie database has no version.")
        }
        return version
    }
}

/// Reads and replaces the Claude app's sign-in, quitting the app around the write and confirming the
/// account it loads when it reopens.
struct ClaudeDesktopSignIn: Sendable {
    let paths: ClaudeDesktopPaths
    let app: any ManagedApp
    var quitTimeout: Duration = .seconds(20)
    var confirmTimeout: Duration = .seconds(45)
    var poll: Duration = .milliseconds(250)

    static let claudeApp = RunningAppControl(
        bundleIdentifier: "com.anthropic.claudefordesktop", fallbackPath: "/Applications/Claude.app")

    struct Current {
        /// Nil while the log names a different account than the settings file, which happens while the
        /// app is still loading a new sign-in, or when the log names none and no saved sign-in matches.
        var identity: String?
        var login: ClaudeDesktopLogin
    }

    /// Nil when the Claude app isn't installed or is signed out. `savedIdentity` names a sign-in from its
    /// saved copy when the log names no account, as after a cleaning tool deletes the logs.
    func current(savedIdentity: (ClaudeDesktopLogin) -> String?) throws -> Current? {
        guard FileManager.default.fileExists(atPath: paths.config.path) else { return nil }
        let login = try ClaudeDesktopFiles.read(paths)
        guard login.hasTokens, let accountID = login.accountID else { return nil }
        let logged = ClaudeDesktopLog.currentIdentity(log: paths.log) ?? savedIdentity(login)
        let identity = logged.flatMap { $0.hasPrefix(accountID + "/") ? $0 : nil }
        return Current(identity: identity, login: login)
    }

    func payload(of login: ClaudeDesktopLogin) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(login)
    }

    func login(fromPayload payload: Data) -> ClaudeDesktopLogin? {
        try? JSONDecoder().decode(ClaudeDesktopLogin.self, from: payload)
    }

    /// Returns whether the app was running (and is now closed).
    func quit() async throws -> Bool {
        guard await app.isRunning() else { return false }
        await app.requestQuit()
        let app = self.app
        let deadline = ContinuousClock.now + quitTimeout
        while await app.isRunning() {
            guard ContinuousClock.now < deadline, !Task.isCancelled else {
                throw SwitchError("The Claude app stayed open, so nothing was changed. Close any dialog it is showing, then try again.")
            }
            try? await Task.sleep(for: poll)
        }
        return true
    }

    /// The app opened on the logout page: the server no longer accepts the saved session.
    struct SessionEnded: Error {}

    /// Opens the app and waits for its log to name the account it loaded. Throws `SessionEnded` when the
    /// app lands on the logout page first.
    func reopen(expecting identity: String) async throws {
        let offset = ClaudeDesktopLog.size(of: paths.log)
        do {
            try await app.open()
        } catch {
            throw SwitchError("The new sign-in is in place, but the Claude app did not reopen. Open it from Applications.")
        }
        let deadline = ContinuousClock.now + confirmTimeout
        var loaded = ClaudeDesktopLog.identity(in: paths.log, after: offset)
        while loaded == nil, ContinuousClock.now < deadline, !Task.isCancelled {
            if ClaudeDesktopLog.loggedOutSince(offset, in: paths.log) { throw SessionEnded() }
            try? await Task.sleep(for: poll)
            loaded = ClaudeDesktopLog.identity(in: paths.log, after: offset)
        }
        guard let loaded else {
            throw SwitchError("The Claude app has not loaded the account yet. If it shows a sign-in screen, the saved sign-in has expired: sign in to the account in the Claude app again.")
        }
        guard loaded == identity else {
            throw SwitchError("The Claude app opened a different account. Its saved sign-in may have expired: sign in to the account in the Claude app again.")
        }
    }
}
