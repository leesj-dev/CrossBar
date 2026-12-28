import Foundation

/// Reads the account the Claude app loaded from `main.log`.
enum ClaudeAppLog {
    /// The app logs this when an account finishes loading its Code sessions.
    /// The pattern is a constant, so it can only fail while it is being written.
    private static let pattern = try! NSRegularExpression( // swiftlint:disable:this force_try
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
    /// no one here; a change checks that case itself (see `loggedOutSince`). An account that loaded again after
    /// its logout isn't in the result: it has signed in again, or the logout was another window's.
    static func endedSessions(in text: String) -> [String: Date] {
        var ended: [String: Date] = [:]
        var current: String?
        text.enumerateLines { line, _ in
            if line.contains(startMarker) {
                current = nil
            } else if let loaded = identity(in: line) {
                current = loaded
                ended[loaded] = nil
            } else if line.contains(logoutMarker), let account = current,
                      let date = timestamp.date(from: String(line.prefix(19))) {
                ended[account] = max(ended[account] ?? date, date)
                current = nil
            }
        }
        return ended
    }

    static func endedSessions(log: URL) -> [String: Date] { endedSessions(in: recent(log)) }

    /// The account the app loaded last, when that was after `date`.
    static func identity(in log: URL, since date: Date) -> String? {
        var last: String?
        recent(log).enumerateLines { line, _ in
            guard let loaded = identity(in: line) else { return }
            last = timestamp.date(from: String(line.prefix(19))).map { $0 >= date } == true ? loaded : nil
        }
        return last
    }

    private static func recent(_ log: URL, tailBytes: UInt64 = 4 * 1024 * 1024) -> String {
        func tail(_ url: URL) -> String {
            let size = size(of: url)
            return text(of: url, from: size > tailBytes ? size - tailBytes : 0)
        }
        return tail(rotated(log)) + tail(log)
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
