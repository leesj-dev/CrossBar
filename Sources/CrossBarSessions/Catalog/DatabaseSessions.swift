import Foundation
import os
import SQLite3

/// Sessions that a tool keeps in SQLite databases.
final class DatabaseSessions: Sendable {
    private let log: @Sendable (String) -> Void
    /// What each database held when it was last read, and whether it can't be read since.
    private let lastRead = OSAllocatedUnfairLock<[String: (sessions: [SessionSummary], hasFailed: Bool)]>(initialState: [:])

    init(log: @escaping @Sendable (String) -> Void) { self.log = log }

    /// The sessions `query` selects, made by `session` from its rows. A query of nil is for a database without them.
    /// One that can't be read now, because the tool is writing to it, still has the sessions it had before.
    func candidates(
        in databases: [URL], query: (OpaquePointer) throws -> String?, session: (SQLiteRow) -> SessionSummary?
    ) -> [SessionCandidate] {
        databases.flatMap { database in
            let path = database.path
            let sessions: [SessionSummary]
            do {
                sessions = try SQLiteSnapshotReader.withDatabase(at: database) { db in
                    try query(db).map { try Self.rows(of: $0, in: db, session) } ?? []
                }
                lastRead.withLock { $0[path] = (sessions, false) }
            } catch {
                let last = lastRead.withLock { last in
                    defer { last[path] = (last[path]?.sessions ?? [], true) }
                    return last[path] ?? ([], false)
                }
                if !last.hasFailed { log("\(database.lastPathComponent) can't be read: \(error)") }
                sessions = last.sessions
            }
            return sessions.map { session in
                SessionCandidate(lastActivity: session.lastActivity, path: path) { session }
            }
        }
    }

    private static func rows(of query: String, in db: OpaquePointer, _ session: (SQLiteRow) -> SessionSummary?) throws -> [SessionSummary] {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, query, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard prepared == SQLITE_OK, let statement else { throw SQLiteReaderError.failed(prepared) }
        var sessions: [SessionSummary] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: session(SQLiteRow(statement: statement)).map { sessions.append($0) }
            case SQLITE_DONE: return sessions
            case let status: throw SQLiteReaderError.failed(status)
            }
        }
    }
}

/// The row a statement is at. SQLite converts a value of another type.
struct SQLiteRow {
    let statement: OpaquePointer

    func text(_ column: Int32) -> String? { sqlite3_column_text(statement, column).map { String(cString: $0) } }
    func number(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
}
