import Foundation
import SQLite3

/// What SQLite refused. Its own text can hold the path of the database, so this has only the code.
struct SQLiteError: Error, Equatable, CustomStringConvertible {
    /// Nil for a value of another type than expected.
    let code: Int32?

    static let unexpectedValue = SQLiteError(code: nil)
    var description: String { code.map { String(cString: sqlite3_errstr($0)) } ?? "unexpected value in the database" }
}

/// Something that can be stored. `nil` of any of them is NULL.
protocol SQLiteValue {
    func bind(_ statement: OpaquePointer, _ index: Int32) -> Int32
}

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

extension Int: SQLiteValue {
    func bind(_ statement: OpaquePointer, _ index: Int32) -> Int32 { sqlite3_bind_int64(statement, index, Int64(self)) }
}

extension Double: SQLiteValue {
    func bind(_ statement: OpaquePointer, _ index: Int32) -> Int32 { sqlite3_bind_double(statement, index, self) }
}

extension String: SQLiteValue {
    func bind(_ statement: OpaquePointer, _ index: Int32) -> Int32 {
        var text = self
        return text.withUTF8 { bytes in
            let start = UnsafeRawPointer(bytes.baseAddress)?.assumingMemoryBound(to: CChar.self) ?? empty
            return sqlite3_bind_text(statement, index, start, Int32(bytes.count), transient)
        }
    }
}

/// So that an empty text isn't taken for NULL.
nonisolated(unsafe) private let empty: UnsafePointer<CChar> = UnsafePointer(strdup(""))

extension Data: SQLiteValue {
    func bind(_ statement: OpaquePointer, _ index: Int32) -> Int32 {
        guard !isEmpty else { return sqlite3_bind_zeroblob(statement, index, 0) }
        return withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), transient) }
    }
}

extension Optional: SQLiteValue where Wrapped: SQLiteValue {
    func bind(_ statement: OpaquePointer, _ index: Int32) -> Int32 {
        map { $0.bind(statement, index) } ?? sqlite3_bind_null(statement, index)
    }
}

/// One row of an answer. It throws `unexpectedValue` for another type, and is only good inside the closure that gets it.
struct SQLiteRow {
    fileprivate let statement: OpaquePointer

    func isNull(_ column: Int32) -> Bool { sqlite3_column_type(statement, column) == SQLITE_NULL }

    func int(_ column: Int32) throws -> Int {
        guard sqlite3_column_type(statement, column) == SQLITE_INTEGER else { throw SQLiteError.unexpectedValue }
        return Int(sqlite3_column_int64(statement, column))
    }

    /// A whole number is one too.
    func double(_ column: Int32) throws -> Double {
        let type = sqlite3_column_type(statement, column)
        guard type == SQLITE_FLOAT || type == SQLITE_INTEGER else { throw SQLiteError.unexpectedValue }
        return sqlite3_column_double(statement, column)
    }

    func text(_ column: Int32) throws -> String {
        guard sqlite3_column_type(statement, column) == SQLITE_TEXT, let text = sqlite3_column_text(statement, column) else {
            throw SQLiteError.unexpectedValue
        }
        let bytes = UnsafeBufferPointer(start: text, count: Int(sqlite3_column_bytes(statement, column)))
        guard let value = String(validating: bytes, as: UTF8.self) else { throw SQLiteError.unexpectedValue }
        return value
    }

    func blob(_ column: Int32) throws -> Data {
        guard sqlite3_column_type(statement, column) == SQLITE_BLOB else { throw SQLiteError.unexpectedValue }
        guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
    }

    func intOrNil(_ column: Int32) throws -> Int? { isNull(column) ? nil : try int(column) }
    func doubleOrNil(_ column: Int32) throws -> Double? { isNull(column) ? nil : try double(column) }
    func textOrNil(_ column: Int32) throws -> String? { isNull(column) ? nil : try text(column) }
}

/// A connection to one database, for one thread at a time. Statements are prepared once and kept.
final class SQLite {
    private let connection: OpaquePointer
    private var statements: [String: OpaquePointer] = [:]

    /// `:memory:` is a database that only exists here. The file has to be there already.
    init(path: String, readOnly: Bool = false) throws {
        var connection: OpaquePointer?
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE) | SQLITE_OPEN_NOMUTEX
        let status = sqlite3_open_v2(path, &connection, flags, nil)
        guard status == SQLITE_OK, let connection else {
            sqlite3_close_v2(connection)
            throw SQLiteError(code: status)
        }
        self.connection = connection
        sqlite3_busy_timeout(connection, 5000)
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close_v2(connection)
    }

    /// How many rows were changed since it was opened.
    var totalChanges: Int { Int(sqlite3_total_changes64(connection)) }

    /// Runs several statements without values.
    func script(_ sql: String) throws { try check(sqlite3_exec(connection, sql, nil, nil, nil)) }

    /// Runs one statement and says how many rows it changed.
    @discardableResult
    func run(_ sql: String, _ values: [any SQLiteValue] = []) throws -> Int {
        let before = totalChanges
        try forEach(sql, values) { _ in true }
        return totalChanges - before
    }

    func all<Value>(_ sql: String, _ values: [any SQLiteValue] = [], _ read: (SQLiteRow) throws -> Value) throws -> [Value] {
        var found: [Value] = []
        try forEach(sql, values) { row in
            found.append(try read(row))
            return true
        }
        return found
    }

    func first<Value>(_ sql: String, _ values: [any SQLiteValue] = [], _ read: (SQLiteRow) throws -> Value) throws -> Value? {
        var found: Value?
        try forEach(sql, values) { row in
            found = try read(row)
            return false
        }
        return found
    }

    /// Goes through the rows until `body` returns false. Inside `body`, the same SQL must not be run again.
    func forEach(_ sql: String, _ values: [any SQLiteValue] = [], _ body: (SQLiteRow) throws -> Bool) throws {
        let statement = try prepare(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        for (index, value) in values.enumerated() { try check(value.bind(statement, Int32(index + 1))) }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: guard try body(SQLiteRow(statement: statement)) else { return }
            case SQLITE_DONE: return
            case let status: throw SQLiteError(code: status)
            }
        }
    }

    /// Everything in `body` or, when it throws, nothing. Not inside another one.
    func transaction<Value>(_ body: () throws -> Value) throws -> Value {
        try script("BEGIN")
        do {
            let value = try body()
            try script("COMMIT")
            return value
        } catch {
            try? script("ROLLBACK")
            throw error
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        if let known = statements[sql] { return known }
        var statement: OpaquePointer?
        try check(sqlite3_prepare_v3(connection, sql, -1, UInt32(SQLITE_PREPARE_PERSISTENT), &statement, nil))
        guard let statement else { throw SQLiteError(code: SQLITE_MISUSE) }
        statements[sql] = statement
        return statement
    }

    private func check(_ status: Int32) throws {
        guard status == SQLITE_OK else { throw SQLiteError(code: status) }
    }
}
