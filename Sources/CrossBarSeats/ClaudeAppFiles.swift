import CrossBarFiles
import Foundation
import SQLite3

/// Where the Claude app keeps its sign-in. Its Code tab runs Claude Code with this sign-in's token, not
/// with Claude Code's own Keychain item.
struct ClaudeAppPaths: Sendable, Equatable {
    /// `config.json`: the encrypted OAuth token cache, and the account and organization in use.
    let config: URL
    /// Chromium's cookie database: the claude.ai session cookies.
    let cookies: URL
    /// `main.log`: the proof of which account the app loaded, and of a logout.
    let log: URL

    /// The data folder of the app's own window. A second window has its own, but writes to the same log.
    let folder: URL

    init(home: URL) {
        folder = home.appendingPathComponent("Library/Application Support/Claude", isDirectory: true)
        config = folder.appendingPathComponent("config.json")
        cookies = folder.appendingPathComponent("Cookies")
        log = home.appendingPathComponent("Library/Logs/Claude/main.log")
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
struct ClaudeAppLogin: Codable, Equatable, Sendable {
    var config: [String: String]
    var cookieSchema: Int
    var cookies: [CookieRow]

    /// The app follows the `lastActiveOrg` cookie and notes the organization here only when that cookie
    /// changes, so it has to be replaced together with the cookies.
    static let organizationKey = "lastActiveOrgUuid"
    static let configKeys = ["oauth:tokenCache", "oauth:tokenCacheV2", "lastKnownAccountUuid", organizationKey]

    var accountID: String? { config["lastKnownAccountUuid"] }
    var organizationID: String? { config[Self.organizationKey] }
    var hasTokens: Bool { config["oauth:tokenCacheV2"] != nil || config["oauth:tokenCache"] != nil }
    var hasSessionKey: Bool { cookies.contains { $0["name"]?.text == "sessionKey" } }
    var isSignedOut: Bool { !hasTokens && !hasSessionKey }
    /// Names the session without its key: the app encrypts equal cookies to equal bytes.
    var session: String? {
        cookie("sessionKey").flatMap { try? JSONEncoder().encode($0) }.map(sha256Hex)
    }
    /// Only a sign-in with both its tokens and its session cookie reopens signed in.
    var isComplete: Bool { hasTokens && hasSessionKey }

    /// Whether both hold one session of one account in one organization. The app encrypts equal cookies to
    /// equal bytes, so they compare without its key.
    func isSameSession(as other: ClaudeAppLogin) -> Bool {
        guard let accountID, accountID == other.accountID else { return false }
        return ["sessionKey", "lastActiveOrg"].allSatisfy { name in
            let value = cookie(name)
            return value != nil && value == other.cookie(name)
        }
    }

    static func signedOut(_ cookieSchema: Int) -> ClaudeAppLogin {
        ClaudeAppLogin(config: [:], cookieSchema: cookieSchema, cookies: [])
    }

    /// Whether both have the same tokens, byte for byte. The organization is left out: older copies have none.
    func hasTokens(of other: ClaudeAppLogin) -> Bool {
        Self.configKeys.allSatisfy { $0 == Self.organizationKey || config[$0] == other.config[$0] }
    }

    func hasCookies(of other: ClaudeAppLogin) -> Bool {
        ["sessionKey", "lastActiveOrg"].allSatisfy { cookie($0) == other.cookie($0) }
    }

    /// Whether both halves belong to the account and organization of `other`, whose tokens may be older.
    func isWhole(like other: ClaudeAppLogin) -> Bool {
        isComplete && accountID == other.accountID && organizationID == other.organizationID && hasCookies(of: other)
    }

    /// Whether nothing that names the account changed between two reads.
    func isUnchanged(since other: ClaudeAppLogin) -> Bool {
        accountID == other.accountID && organizationID == other.organizationID
            && hasCookies(of: other)
    }

    /// The sign-in with the organization of `identity`. Copies from earlier versions have none, and writing
    /// one of those would leave the app without it.
    func inOrganization(of identity: String) -> ClaudeAppLogin {
        var login = self
        let parts = identity.split(separator: "/", maxSplits: 1)
        login.config[Self.organizationKey] = parts.count == 2 ? String(parts[1]) : nil
        return login
    }

    func payload() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(self)
    }

    private func cookie(_ name: String) -> CookieValue? {
        cookies.first { $0["name"]?.text == name }?["encrypted_value"]
    }
}

private let hostList = "'claude.ai','.claude.ai'"
private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private func formatChanged() -> SeatError {
    SeatError("The Claude app changed its cookie format since this account was saved. Sign in to it in the Claude app again.")
}

/// The Claude app's sign-in files: `config.json` and the claude.ai rows of its cookie database.
enum ClaudeAppFiles {
    static func read(_ paths: ClaudeAppPaths) throws -> ClaudeAppLogin {
        let config = try readConfig(paths.config)
        let db = try open(paths.cookies, write: false)
        defer { sqlite3_close(db) }
        let cookies = try query(db, "SELECT * FROM cookies WHERE host_key IN (\(hostList)) ORDER BY host_key, name, path")
        return ClaudeAppLogin(
            config: config.compactMapValues { $0 as? String }.filter { ClaudeAppLogin.configKeys.contains($0.key) },
            cookieSchema: try schemaVersion(db), cookies: cookies)
    }

    /// Cookies first, then config; a config failure puts `previous`'s cookies back.
    static func write(_ login: ClaudeAppLogin, previous: ClaudeAppLogin, _ paths: ClaudeAppPaths) throws {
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
            throw SeatError("The Claude app's settings file could not be read.")
        }
        return config
    }

    /// Replaces the claude.ai cookies in one transaction; any failure leaves the table as it was.
    private static func writeCookies(_ login: ClaudeAppLogin, _ paths: ClaudeAppPaths) throws {
        let db = try open(paths.cookies, write: true)
        defer { sqlite3_close(db) }
        guard try schemaVersion(db) == login.cookieSchema else { throw formatChanged() }
        let columns = Set(try query(db, "PRAGMA table_info(cookies)").compactMap { $0["name"]?.text })
        guard login.cookies.allSatisfy({ Set($0.keys).isSubset(of: columns) }) else { throw formatChanged() }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            throw SeatError("The Claude app's cookie database is busy.")
        }
        var committed = false
        defer { if !committed { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }
        guard sqlite3_exec(db, "DELETE FROM cookies WHERE host_key IN (\(hostList))", nil, nil, nil) == SQLITE_OK else {
            throw SeatError("The Claude app's sign-in cookies could not be replaced.")
        }
        for row in login.cookies {
            let names = row.keys.sorted()
            let sql = "INSERT INTO cookies (\(names.map { "\"\($0)\"" }.joined(separator: ","))) "
                + "VALUES (\(names.map { _ in "?" }.joined(separator: ",")))"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw SeatError("The saved sign-in cookies could not be written.")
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
                throw SeatError("The saved sign-in cookies could not be written.")
            }
        }
        guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
            throw SeatError("The saved sign-in cookies could not be written.")
        }
        committed = true
    }

    /// Replaces only the sign-in entries; every other setting and the file's permissions are kept.
    private static func writeConfig(_ entries: [String: String], _ paths: ClaudeAppPaths) throws {
        var config = try readConfig(paths.config)
        for key in ClaudeAppLogin.configKeys { config[key] = entries[key] }
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .withoutEscapingSlashes])
        let mode = (try? FileManager.default.attributesOfItem(atPath: paths.config.path))?[.posixPermissions] as? Int ?? 0o600
        do {
            try replaceAtomically(data, at: paths.config, mode: mode)
        } catch {
            throw SeatError("The Claude app's settings file could not be replaced.")
        }
    }

    private static func open(_ url: URL, write: Bool) throws -> OpaquePointer {
        var db: OpaquePointer?
        let flags = (write ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY) | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK, let db else {
            if db != nil { sqlite3_close(db) }
            throw SeatError("The Claude app's cookie database could not be opened.")
        }
        sqlite3_busy_timeout(db, 2000)
        return db
    }

    private static func query(_ db: OpaquePointer, _ sql: String) throws -> [CookieRow] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SeatError("The Claude app's cookie database has an unexpected format.")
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
        guard result == SQLITE_DONE else { throw SeatError("The Claude app's cookie database is busy. Try again.") }
        return rows
    }

    private static func schemaVersion(_ db: OpaquePointer) throws -> Int {
        guard let value = try query(db, "SELECT value FROM meta WHERE key='version'").first?["value"]?.text,
              let version = Int(value) else {
            throw SeatError("The Claude app's cookie database has no version.")
        }
        return version
    }
}
