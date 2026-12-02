import Foundation
import SQLite3

public enum SQLiteReaderError: Error, Sendable {
    case openFailed(Int32)
    case changedWhileCopying
}

/// Opens a SQLite database read-only, falling back to a temporary snapshot copy (including any `-wal`
/// sidecar) when WAL mode prevents opening in place without write access to the parent directory.
public enum SQLiteSnapshotReader {
    private static func openDatabase(at url: URL, readWrite: Bool) -> OpaquePointer? {
        var db: OpaquePointer?
        let mode = readWrite ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY
        let flags = mode | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        sqlite3_busy_timeout(db, 1000)
        return db
    }

    public static func withDatabase<T>(at url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        if let db = openDatabase(at: url, readWrite: false) {
            if probe(db) {
                defer { sqlite3_close(db) }
                return try body(db)
            }
            sqlite3_close(db)
        }
        return try withSnapshotCopy(of: url, body)
    }

    private static func probe(_ db: OpaquePointer) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master LIMIT 1", -1, &stmt, nil) == SQLITE_OK else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        let rc = sqlite3_step(stmt)
        return rc == SQLITE_ROW || rc == SQLITE_DONE
    }

    private struct FileSig: Equatable {
        var ino: UInt64
        var size: Int64
        var mtimeNs: Int64
    }

    private static func statSig(_ path: String) -> FileSig? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        let ns = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        return FileSig(ino: UInt64(st.st_ino), size: Int64(st.st_size), mtimeNs: ns)
    }

    private static func withSnapshotCopy<T>(of url: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        let fm = FileManager.default
        let walURL = URL(fileURLWithPath: url.path + "-wal")
        var lastError: Error = SQLiteReaderError.changedWhileCopying

        for attempt in 0..<3 {
            let tempDir = fm.temporaryDirectory.appendingPathComponent("crossbar-sqlite-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tempDir) }

            let before = (statSig(url.path), statSig(walURL.path))
            let snapshot = tempDir.appendingPathComponent(url.lastPathComponent)
            try fm.copyItem(at: url, to: snapshot)
            if before.1 != nil {
                let walSnapshot = URL(fileURLWithPath: snapshot.path + "-wal")
                try? fm.copyItem(at: walURL, to: walSnapshot)
            }
            let after = (statSig(url.path), statSig(walURL.path))
            if before != after {
                lastError = SQLiteReaderError.changedWhileCopying
                if attempt < 2 {
                    Thread.sleep(forTimeInterval: 0.05)
                    continue
                }
                throw lastError
            }

            // Open the private snapshot copy read-write so SQLite can create its own `-shm` sidecar
            // and replay pending WAL frames, while never touching the original database files.
            guard let db = openDatabase(at: snapshot, readWrite: true) else {
                throw SQLiteReaderError.openFailed(SQLITE_CANTOPEN)
            }
            defer { sqlite3_close(db) }
            guard probe(db) else {
                throw SQLiteReaderError.openFailed(SQLITE_CANTOPEN)
            }
            return try body(db)
        }
        throw lastError
    }

    public static func tableNames(in db: OpaquePointer) -> Set<String> {
        var names = Set<String>()
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table'", -1, &stmt, nil) == SQLITE_OK else {
            return names
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cstr = sqlite3_column_text(stmt, 0) {
                names.insert(String(cString: cstr))
            }
        }
        return names
    }

    public static func columnNames(in db: OpaquePointer, table: String) -> Set<String> {
        var names = Set<String>()
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &stmt, nil) == SQLITE_OK else {
            return names
        }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cstr = sqlite3_column_text(stmt, 1) {
                names.insert(String(cString: cstr))
            }
        }
        return names
    }
}
