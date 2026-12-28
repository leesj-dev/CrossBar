import Foundation

/// Why an import did nothing, for the command line.
public struct HistoryImportError: Error, Equatable, Sendable {
    public let message: String
}

/// Copies the limit history of agentsview, which it keeps in `~/.agentsview/sessions.db`.
public enum HistoryImport {
    /// What `crossbar accounts --json` prints.
    private struct Accounts: Decodable {
        struct Entry: Decodable { var key: String? }

        var schema: String
        var mac: String?
        var accounts: [String: Entry]
    }

    struct Summary: CustomStringConvertible {
        var read = 0
        var added = 0
        var present = 0
        var skipped = 0
        /// By card id, the name and the last time of accounts without a key.
        var unmatched: [String: (name: String, last: Int)] = [:]

        var description: String {
            let counts = "\(read) rows read, \(added) added, \(present) already there, \(skipped) skipped"
            let lines = unmatched.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }.map { card, account in
                "\nno account in CrossBar for \(card) (\(account.name)), last read \(Clock.utcText(account.last))"
            }
            return counts + lines.joined()
        }
    }

    /// Imports the file `from` and returns what to print. `accounts` is what `crossbar accounts --json` printed.
    public static func run(dataFolder: URL, from: URL, accounts: URL, dryRun: Bool) throws -> String {
        let lock: Int32?
        do {
            try DataFolder.prepare(dataFolder)
            lock = try DataFolder.lock(dataFolder)
        } catch {
            throw HistoryImportError(message: "can't use the data folder: \(error)")
        }
        guard let lock else { throw HistoryImportError(message: "Quit CrossBar first.") }
        defer { close(lock) }

        guard let content = try? Data(contentsOf: accounts) else { throw HistoryImportError(message: "Can't read the accounts file.") }
        guard let list = try? JSONDecoder().decode(Accounts.self, from: content), list.schema == "crossbar.accounts.v1" else {
            throw HistoryImportError(message: "The accounts file isn't from crossbar accounts --json.")
        }
        guard let mac = list.mac?.lowercased(), Secret.isUUID(mac) else {
            throw HistoryImportError(message: "The accounts file doesn't name its Mac. Update CrossBar and create it again.")
        }

        let source: SQLite
        do {
            source = try SQLite(path: from.path, readOnly: true)
        } catch {
            throw HistoryImportError(message: "Can't open the agentsview file: \(reason(error)).")
        }
        // One state of the file for all that is read, while agentsview may go on writing. Closing ends it.
        do { try source.script("BEGIN") } catch { throw HistoryImportError(message: reason(error)) }
        let exists: Bool
        do {
            exists = try hasTable(source, "plan_limit_samples")
        } catch {
            throw HistoryImportError(message: "Can't read the agentsview file: \(reason(error)).")
        }
        guard exists else { throw HistoryImportError(message: "This file has no limit history.") }

        let database: Database
        do {
            database = try Database(folder: dataFolder)
        } catch {
            switch error {
            case .newer: throw HistoryImportError(message: "the database is from a newer version")
            case .unreadable(let reason): throw HistoryImportError(message: "can't open the database: \(reason)")
            }
        }
        let summary: Summary
        do {
            let target = database.connection
            try target.script("BEGIN")
            // A failure leaves it open, and closing the database undoes it.
            summary = try copy(from: source, into: database, keys: list.accounts.compactMapValues(\.key), mac: mac)
            try target.script(dryRun ? "ROLLBACK" : "COMMIT")
        } catch {
            throw HistoryImportError(message: "The import failed: \(reason(error)).")
        }
        return summary.description + (dryRun ? "\nThis was a dry run. Nothing was changed." : "")
    }

    private static func reason(_ error: any Error) -> String { (error as? SQLiteError)?.description ?? "unexpected error" }

    private static func hasTable(_ source: SQLite, _ name: String) throws -> Bool {
        try source.first("SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name = ?1", [name]) { try $0.int(0) } ?? 0 > 0
    }

    /// `keys` has the account key of each card id. Call it inside a transaction of `database`.
    static func copy(from source: SQLite, into database: Database, keys: [String: String], mac: String) throws -> Summary {
        // Before 824f78eff agentsview didn't store plans. Today's plan may not be the one of that time.
        let plans = try source.first("SELECT count(*) FROM pragma_table_info('plan_limit_samples') WHERE name = 'plan'") {
            try $0.int(0)
        } ?? 0
        var summary = Summary()
        try source.forEach("""
            SELECT account_id, resource_key, fetched_at, used, limit_value, resets_at, window_seconds, \(plans > 0 ? "plan" : "NULL")
            FROM plan_limit_samples ORDER BY account_id, resource_key, fetched_at
            """) { row in
            summary.read += 1
            guard let (card, resource, sample) = reading(row) else {
                summary.skipped += 1
                return true
            }
            let key: String
            if let known = keys[card] {
                key = known
            } else {
                let last = max(sample.fetchedAt, summary.unmatched[card]?.last ?? 0)
                summary.unmatched[card] = ("", last)
                key = "\(String(card.unicodeScalars.prefix { $0 != "@" })):legacy-\(card)"
            }
            if try database.store(account: key, resource: resource, mac: mac, sample, onConflict: .keep) {
                summary.added += 1
            } else {
                summary.present += 1
            }
            return true
        }
        if try hasTable(source, "plan_limit_accounts") {
            for card in Array(summary.unmatched.keys) {
                let name = try source.first("SELECT display_name FROM plan_limit_accounts WHERE account_id = ?1", [card]) { try $0.text(0) }
                if let name { summary.unmatched[card]?.name = name }
            }
        }
        return summary
    }

    /// One row as card id, resource and reading, or nil if it has no percentage.
    private static func reading(_ row: SQLiteRow) -> (card: String, resource: String, sample: Sample)? {
        func time(_ column: Int32) -> Int? { (try? row.text(column)).flatMap(Clock.parse) }
        guard let fetchedAt = time(2), let used = try? row.double(3), let limit = try? row.double(4), limit > 0,
            let card = try? row.text(0), let resource = try? row.text(1)
        else { return nil }
        let seconds = (try? row.int(6)).flatMap { $0 >= 1 && $0 < Clock.endOfTime ? $0 : nil }
        let plan = (try? row.text(7)).flatMap { $0.isEmpty ? nil : $0 }
        let sample = Sample(fetchedAt: fetchedAt, used: used, limit: limit, resetsAt: time(5), windowSeconds: seconds, plan: plan)
        return (card, resource, sample)
    }
}
