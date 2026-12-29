import Foundation
import XCTest
@testable import CrossBarServer

final class DatabaseTests: XCTestCase {
    private func mode(_ file: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue & 0o777
    }

    private func version(_ connection: SQLite) throws -> Int? {
        try connection.first("PRAGMA user_version") { try $0.int(0) }
    }

    /// The file of a database that isn't there yet.
    private func emptyFile(in folder: URL) throws -> SQLite {
        let file = folder.appendingPathComponent("crossbar.db")
        try Data().write(to: file)
        return try SQLite(path: file.path)
    }

    private func assertUnreadable(_ folder: URL, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try Database(folder: folder), file: file, line: line) { error in
            guard case OpenError.unreadable = error else { return XCTFail("\(error)", file: file, line: line) }
        }
    }

    func testANewDatabaseIsMigratedAndPrivate() throws {
        let folder = try temporaryFolder().appendingPathComponent("a/Server")
        try DataFolder.prepare(folder)
        try autoreleasepool {
            var log: [String] = []
            let database = try Database(folder: folder) { log.append($0) }
            XCTAssertEqual(log, (1...Database.migrations.count).map { "database is now at version \($0)" })
            try database.store(account: "claude:a", resource: "weekly", mac: "m", sample("2026-12-22T00:00Z", 1), onConflict: .update)
            XCTAssertEqual(try mode(folder), 0o700)
            for file in ["crossbar.db", "crossbar.db-wal", "crossbar.db-shm"] {
                XCTAssertEqual(try mode(folder.appendingPathComponent(file)), 0o600, file)
            }
        }
        let database = try Database(folder: folder)
        XCTAssertEqual(try database.historySince(), t("2026-12-22T00:00Z"))
        XCTAssertEqual(try version(database.connection), Database.migrations.count)
    }

    func testVersionFourRegistrationsCountAsLocal() throws {
        let connection = try SQLite(path: ":memory:")
        for migration in Database.migrations.prefix(4) { try connection.script(migration) }
        try connection.script("""
        PRAGMA user_version = 4;
        INSERT INTO device(id, name, token_hash, role, mac, created_at, last_seen_at)
        VALUES ('device', 'Book', X'0102', 'mac', 'book', 1, 2);
        """)
        let database = try Database(connection)
        let device = try XCTUnwrap(database.device(tokenHash: Data([1, 2])))
        XCTAssertTrue(device.came)
        XCTAssertEqual(device.mac, "book")
    }

    func testTheReadingsOfTheFirstVersionAreKept() throws {
        let connection = try SQLite(path: ":memory:")
        try connection.script(Database.migrations[0])
        try connection.script("PRAGMA user_version = 1")
        try connection.run("INSERT INTO series(id, account, resource, mac) VALUES (1, 'claude:a', 'weekly', 'm')")
        try connection.run("INSERT INTO sample(series, fetched_at, used, limit_value) VALUES (1, ?1, 1, 100)", [t("2026-12-22T00:00Z")])
        let database = try Database(connection)
        XCTAssertEqual(try database.historySince(), t("2026-12-22T00:00Z"))
        XCTAssertFalse(try database.revision(.usage, for: "m").isEmpty)
    }

    func testAnExistingFolderIsMadePrivateAndALinkIsRefused() throws {
        let temporary = try temporaryFolder()
        let folder = temporary.appendingPathComponent("Server")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        try DataFolder.prepare(folder)
        XCTAssertEqual(try mode(folder), 0o700)

        let link = temporary.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        XCTAssertThrowsError(try DataFolder.prepare(link))
        XCTAssertThrowsError(try DataFolder.prepare(URL(fileURLWithPath: link.path + "/", isDirectory: true)))
    }

    func testANewerOrDamagedDatabaseIsRefused() throws {
        let newer = try temporaryFolder()
        try autoreleasepool {
            try Database(folder: newer).connection.script("PRAGMA user_version = \(Database.migrations.count + 1)")
        }
        XCTAssertThrowsError(try Database(folder: newer)) { XCTAssertEqual($0 as? OpenError, .newer) }

        let damaged = try temporaryFolder()
        try Data("not a database, but long enough to have a header".utf8).write(to: damaged.appendingPathComponent("crossbar.db"))
        assertUnreadable(damaged)
    }

    func testAVersionBelowZeroIsRefused() throws {
        let folder = try temporaryFolder()
        try emptyFile(in: folder).script("PRAGMA user_version = -1")
        assertUnreadable(folder)
    }

    func testAFailedMigrationChangesNothing() throws {
        let folder = try temporaryFolder()
        let other = try emptyFile(in: folder)
        try other.script("CREATE TABLE sample(x)")
        assertUnreadable(folder)
        XCTAssertEqual(try other.first("SELECT count(*) FROM sqlite_schema WHERE name = 'series'") { try $0.int(0) }, 0)
    }

    func testTheFolderIsForOneServerAtATime() throws {
        let folder = try temporaryFolder()
        let first = try XCTUnwrap(DataFolder.lock(folder))
        XCTAssertNil(try DataFolder.lock(folder))
        XCTAssertEqual(try mode(folder.appendingPathComponent("lock")), 0o600)
        close(first)
        let second = try XCTUnwrap(DataFolder.lock(folder))
        close(second)
    }

    func testAReadingIsCorrectedOrKept() throws {
        let database = try Database.inMemory()
        var reading = sample("2026-12-22T00:00Z", 1)
        func store(_ onConflict: OnConflict) throws -> Bool {
            try database.store(account: "claude:a", resource: "weekly", mac: "m", reading, onConflict: onConflict)
        }
        func samples() throws -> [Sample] { try database.samples(account: "claude:a", resource: "weekly", from: 0, to: .max) }
        XCTAssertTrue(try store(.update))
        let changes = database.connection.totalChanges
        XCTAssertFalse(try store(.update))
        XCTAssertEqual(database.connection.totalChanges, changes, "the same reading is not written again")
        reading.plan = "Max"
        XCTAssertFalse(try store(.keep))
        XCTAssertNil(try samples().first?.plan)
        XCTAssertFalse(try store(.update))
        XCTAssertEqual(try samples(), [reading])
    }

    func testEachDayComesFromTheMacWithMostReadings() throws {
        let database = try Database.inMemory()
        for (mac, at, used) in [
            ("b", "2026-12-20T10:00Z", 1.0),
            ("b", "2026-12-20T11:00Z", 2),
            ("a", "2026-12-20T12:00Z", 3),
            ("b", "2026-12-21T10:00Z", 4),
            ("a", "2026-12-21T09:00Z", 5),
            ("a", "2026-12-22T09:00Z", 6)
        ] {
            try database.store(account: "claude:a", resource: "weekly", mac: mac, sample(at, used), onConflict: .update)
        }
        let used = try database.samples(account: "claude:a", resource: "weekly", from: 0, to: .max).map(\.used)
        XCTAssertEqual(used, [1, 2, 5, 6])
    }

    func testTheWindowIsTheLatestKnownOne() throws {
        let database = try Database.inMemory()
        func window(_ now: String) throws -> Int? { try database.windowSeconds(account: "claude:a", resource: "weekly", now: t(now)) }
        for (at, seconds) in [("2026-12-20T10:00Z", 18_000), ("2026-12-21T10:00Z", 604_800), ("2026-12-22T10:00Z", nil)] {
            var reading = sample(at, 1)
            reading.windowSeconds = seconds
            try database.store(account: "claude:a", resource: "weekly", mac: "m", reading, onConflict: .update)
        }
        XCTAssertNil(try window("2026-12-19T00:00Z"))
        XCTAssertEqual(try window("2026-12-20T12:00Z"), 18_000)
        XCTAssertEqual(try window("2026-12-23T00:00Z"), 604_800)
    }

    func testATimeFarFromNowIsSeenAgain() throws {
        let database = try Database.inMemory()
        let device = Device(id: "d", name: "Phone", createdAt: 0, lastSeenAt: .min)
        try database.add(device, tokenHash: Data([1]))
        XCTAssertTrue(try database.saw(device, now: 1_000))
        XCTAssertEqual(try database.devices().map(\.lastSeenAt), [1_000])
    }
}
