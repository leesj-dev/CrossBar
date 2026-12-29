import CrossBarMessages
import CrossBarUsage
import Foundation

/// Why the history can't be used.
enum OpenError: Error, Equatable {
    case newer
    case unreadable(String)
}

/// One reading of a limit.
struct Sample: Equatable {
    var fetchedAt: Int
    var used: Double
    /// More than 0.
    var limit: Double
    var resetsAt: Int?
    var windowSeconds: Int?
    var plan: String?
}

enum OnConflict { case update, keep }

/// A phone or a Mac that was connected, with what only the server knows.
struct Device: Equatable {
    var id: String
    var name: String
    /// When a user chose the name. 0 for the one a device has by itself.
    var namedAt = 0
    var canChange = false
    /// The id of a Mac. Nil for a phone.
    var mac: String?
    var createdAt: Int
    var lastSeenAt: Int
    var came = true

    var shown: LinkDevice {
        LinkDevice(id: id, name: name, canChange: canChange, mac: mac, createdAt: createdAt, lastSeenAt: lastSeenAt)
    }
}

/// The database: readings, connected devices, what the Macs used and their sessions, and no account name.
final class Database {
    /// Number *n* takes `user_version` from *n-1* to *n*. Never edit one that was released.
    static let migrations = [
        """
        CREATE TABLE series(
          id INTEGER PRIMARY KEY,
          account TEXT NOT NULL,        -- account key
          resource TEXT NOT NULL,       -- 'session', 'weekly', …
          mac TEXT NOT NULL,            -- the Mac that read it, lowercase UUID
          UNIQUE(account, resource, mac)) STRICT;
        CREATE TABLE sample(
          series INTEGER NOT NULL REFERENCES series(id),
          fetched_at INTEGER NOT NULL,  -- epoch seconds
          used REAL NOT NULL,
          limit_value REAL NOT NULL,    -- > 0
          resets_at INTEGER,
          window_seconds INTEGER,
          plan TEXT,
          PRIMARY KEY(series, fetched_at)) STRICT, WITHOUT ROWID;
        CREATE TABLE device(
          id TEXT PRIMARY KEY,
          name TEXT NOT NULL,
          token_hash BLOB NOT NULL UNIQUE,
          role TEXT NOT NULL,           -- 'view', 'change' or 'mac'
          mac TEXT UNIQUE,              -- the id of a Mac, lowercase UUID
          created_at INTEGER NOT NULL,
          last_seen_at INTEGER NOT NULL) STRICT;
        """,
        """
        CREATE TABLE usage(
          mac TEXT NOT NULL,            -- the Mac that used it, lowercase UUID
          day INTEGER NOT NULL,         -- days since 1970 in UTC
          parts TEXT NOT NULL,          -- a JSON array as the app sent it, empty when the day is gone
          revision INTEGER NOT NULL UNIQUE,  -- grows with every change
          PRIMARY KEY(mac, day)) STRICT;
        CREATE TABLE store(id TEXT NOT NULL) STRICT;  -- one row that names this database
        """,
        """
        ALTER TABLE device ADD COLUMN named_at INTEGER NOT NULL DEFAULT 0;  -- when a user chose the name, or 0
        CREATE TABLE moved(             -- at most one row: the Mac that is the hub in place of this one
          id TEXT NOT NULL,
          name TEXT NOT NULL,
          origin TEXT NOT NULL,
          token TEXT,                   -- what this Mac connects with, until the app has it
          at INTEGER NOT NULL) STRICT;
        """,
        """
        CREATE TABLE sessions(
          mac TEXT NOT NULL,            -- the Mac that has them, lowercase UUID
          day INTEGER NOT NULL,         -- which of 256 groups, by the session's id
          parts TEXT NOT NULL,          -- a JSON array as the app sent it, empty when the group is gone
          revision INTEGER NOT NULL UNIQUE,  -- grows with every change
          PRIMARY KEY(mac, day)) STRICT;
        """,
        "ALTER TABLE device ADD COLUMN came INTEGER NOT NULL DEFAULT 1;"
    ]

    /// How far back `last_seen_at` may be before it is written again.
    private static let seenInterval = 600

    let connection: SQLite
    /// The recent days of usage as last read, by Mac and day, because decoding a month takes more than 0.1 s.
    var readUsage: [String: [Int: (revision: Int, parts: [UsagePart])]] = [:]

    /// Opens the history in a folder that `DataFolder.prepare` made.
    convenience init(folder: URL, log: (String) -> Void = { _ in }) throws(OpenError) {
        let file = folder.appendingPathComponent("crossbar.db")
        do {
            // SQLite gives the files beside it the same mode.
            close(try DataFolder.openPrivate(file))
        } catch {
            throw .unreadable(error.description)
        }
        let connection: SQLite
        do { connection = try SQLite(path: file.path) } catch { throw Self.reason(error) }
        try self.init(connection, log: log)
    }

    init(_ connection: SQLite, log: (String) -> Void = { _ in }) throws(OpenError) {
        self.connection = connection
        do {
            try connection.script("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON;")
            try migrate(log)
            try nameStore()
        } catch {
            throw Self.reason(error)
        }
    }

    static func inMemory() throws -> Database { try Database(SQLite(path: ":memory:")) }

    private static func reason(_ error: any Error) -> OpenError {
        error as? OpenError ?? .unreadable((error as? SQLiteError)?.description ?? "unexpected error")
    }

    private func migrate(_ log: (String) -> Void) throws {
        let version = try connection.first("PRAGMA user_version") { try $0.int(0) } ?? 0
        guard version <= Self.migrations.count else { throw OpenError.newer }
        // No version of CrossBar writes one below 0.
        guard version >= 0 else { throw SQLiteError.unexpectedValue }
        for (index, sql) in Self.migrations.enumerated().dropFirst(version) {
            try connection.transaction { try connection.script(sql + "\nPRAGMA user_version = \(index + 1);") }
            log("database is now at version \(index + 1)")
        }
    }

    // MARK: Readings

    /// Stores one reading and says whether it wasn't there before. Call it inside a transaction.
    @discardableResult
    func store(account: String, resource: String, mac: String, _ sample: Sample, onConflict: OnConflict) throws -> Bool {
        try connection.run(
            "INSERT INTO series(account, resource, mac) VALUES (?1, ?2, ?3) ON CONFLICT DO NOTHING", [account, resource, mac])
        let series = try connection.first(
            "SELECT id FROM series WHERE account = ?1 AND resource = ?2 AND mac = ?3", [account, resource, mac]) { try $0.int(0) }
        let values: [any SQLiteValue] = [
            series, sample.fetchedAt, sample.used, sample.limit, sample.resetsAt, sample.windowSeconds, sample.plan
        ]
        let isNew = try connection.run("INSERT INTO sample VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7) ON CONFLICT DO NOTHING", values) > 0
        if !isNew, onConflict == .update {
            // The app sends every account each time, so most readings are unchanged and need no write.
            try connection.run("""
            UPDATE sample SET (used, limit_value, resets_at, window_seconds, plan) = (?3, ?4, ?5, ?6, ?7)
            WHERE series = ?1 AND fetched_at = ?2
              AND (used, limit_value, resets_at, window_seconds, plan) IS NOT (?3, ?4, ?5, ?6, ?7)
            """, values)
        }
        return isNew
    }

    /// The readings of one limit from `from` through `to`, in order. When several Macs read it, each UTC day comes
    /// from the Mac with the most readings on it.
    func samples(account: String, resource: String, from: Int, to: Int) throws -> [Sample] {
        let rows = try connection.all("""
        SELECT mac, fetched_at, used, limit_value, resets_at, window_seconds, plan
        FROM series JOIN sample ON series = id
        WHERE account = ?1 AND resource = ?2 AND fetched_at BETWEEN ?3 AND ?4
        ORDER BY fetched_at
        """, [account, resource, from, to]) { row in
            (mac: try row.text(0), sample: Sample(
                fetchedAt: try row.int(1), used: try row.double(2), limit: try row.double(3), resetsAt: try row.intOrNil(4),
                windowSeconds: try row.intOrNil(5), plan: try row.textOrNil(6)))
        }
        guard rows.contains(where: { $0.mac != rows[0].mac }) else { return rows.map(\.sample) }
        var counts: [Int: [String: Int]] = [:]
        for row in rows { counts[Clock.utcDay(row.sample.fetchedAt), default: [:]][row.mac, default: 0] += 1 }
        let best = counts.mapValues { macs in macs.min { ($1.value, $0.key) < ($0.value, $1.key) }?.key }
        return rows.filter { best[Clock.utcDay($0.sample.fetchedAt)] == $0.mac }.map(\.sample)
    }

    /// The length of a limit's window as last read, 0 if that was never known, or nil without readings.
    func windowSeconds(account: String, resource: String, now: Int) throws -> Int? {
        try connection.first("""
        SELECT coalesce(window_seconds, 0)
        FROM series JOIN sample ON series = id
        WHERE account = ?1 AND resource = ?2 AND fetched_at <= ?3
        ORDER BY window_seconds IS NULL, fetched_at DESC LIMIT 1
        """, [account, resource, now]) { try $0.int(0) }
    }

    /// Every account that has a series of the resource, also those removed from CrossBar.
    func accounts(resource: String) throws -> [String] {
        try connection.all("SELECT DISTINCT account FROM series WHERE resource = ?1 ORDER BY account", [resource]) { try $0.text(0) }
    }

    /// Every account with a reading in this time.
    func accounts(from: Int, to: Int) throws -> [String] {
        try connection.all("""
        SELECT DISTINCT account FROM series
        WHERE EXISTS (SELECT 1 FROM sample WHERE series = id AND fetched_at BETWEEN ?1 AND ?2)
        """, [from, to]) { try $0.text(0) }
    }

    func historySince() throws -> Int? {
        try connection.first("SELECT min((SELECT min(fetched_at) FROM sample WHERE series = id)) FROM series") { try $0.intOrNil(0) } ?? nil
    }

    // MARK: Devices

    private static let deviceColumns = "id, name, role, mac, created_at, last_seen_at, named_at, came"

    private static func device(_ row: SQLiteRow) throws -> Device {
        Device(
            id: try row.text(0), name: try row.text(1), namedAt: try row.int(6), canChange: try row.text(2) == "change",
            mac: try row.textOrNil(3), createdAt: try row.int(4), lastSeenAt: try row.int(5), came: try row.int(7) != 0)
    }

    func devices() throws -> [Device] {
        try connection.all("SELECT \(Self.deviceColumns) FROM device ORDER BY created_at, id", [], Self.device)
    }

    func device(tokenHash: Data) throws -> Device? {
        try connection.first("SELECT \(Self.deviceColumns) FROM device WHERE token_hash = ?1", [tokenHash], Self.device)
    }

    /// Stores a phone in place of `replaced`, or a Mac in place of its earlier entry.
    func add(_ device: Device, tokenHash: Data, replacing replaced: String? = nil) throws {
        try connection.transaction {
            if let replaced { try connection.run("DELETE FROM device WHERE id = ?1", [replaced]) }
            try connection.run("DELETE FROM device WHERE mac = ?1", [device.mac])
            try connection.run("""
            INSERT INTO device(id, name, token_hash, role, mac, created_at, last_seen_at, named_at, came)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
            """, [
                device.id, device.name, tokenHash, device.mac == nil ? Self.role(device.canChange) : "mac", device.mac,
                device.createdAt, device.lastSeenAt, device.namedAt, device.came ? 1 : 0
            ])
        }
    }

    private static func role(_ canChange: Bool) -> String { canChange ? "change" : "view" }

    func setRole(_ id: String, canChange: Bool) throws {
        try connection.run("UPDATE device SET role = ?2 WHERE id = ?1 AND mac IS NULL", [id, Self.role(canChange)])
    }

    func renameDevice(_ id: String, _ name: String, namedAt: Int) throws {
        try connection.run("UPDATE device SET name = ?2, named_at = ?3 WHERE id = ?1", [id, name, namedAt])
    }

    /// Says whether there was such a device.
    @discardableResult
    func removeDevice(_ id: String) throws -> Bool {
        try connection.run("DELETE FROM device WHERE id = ?1", [id]) > 0
    }

    /// Notes that a device was used, at most once in ten minutes, and says whether the visible time changed.
    func saw(_ device: Device, now: Int) throws -> Bool {
        if !device.came { try connection.run("UPDATE device SET came = 1 WHERE id = ?1", [device.id]) }
        let (since, overflow) = now.subtractingReportingOverflow(device.lastSeenAt)
        if !overflow, (0..<Self.seenInterval).contains(since) { return false }
        try connection.run("UPDATE device SET last_seen_at = ?2 WHERE id = ?1", [device.id, now])
        return true
    }
}
