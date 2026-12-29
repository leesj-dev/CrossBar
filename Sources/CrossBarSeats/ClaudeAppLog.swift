import CrossBarSessions
import Foundation
import os

/// Reads the account the Claude app loaded from `main.log`.
enum ClaudeAppLog {
    /// Only what was written after `offset`, to confirm the account the app loads after it reopens. A log
    /// now smaller than `offset` was rotated meanwhile, so the new log and the rest of `main1.log` are read.
    static func identity(in log: URL, after offset: UInt64) -> String? {
        guard ClaudeLog.size(of: log) >= offset else {
            return ClaudeLog.scan(log, from: 0)?.folderKey ?? ClaudeLog.scan(ClaudeLog.rotated(log), from: offset)?.folderKey
        }
        return ClaudeLog.scan(log, from: offset)?.folderKey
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
            } else if let loaded = ClaudeLog.identity(in: line)?.folderKey {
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

    static func endedSessions(log: URL) -> [String: Date] {
        // Taken before the text is read, so what is written meanwhile is read the next time.
        let stamps = [ClaudeLog.rotated(log), log].map(Stamp.init)
        var text = recent(log)
        // Without a logout nothing has ended, and finding that out line by line takes far longer.
        let loggedOut = text.withUTF8 { memmem($0.baseAddress, $0.count, logoutMarker, logoutMarker.utf8.count) != nil }
        guard loggedOut else { return [:] }
        if let last = lastEnded.withLock({ $0 }), last.stamps == stamps { return last.ended }
        let ended = endedSessions(in: text)
        lastEnded.withLock { $0 = (stamps, ended) }
        return ended
    }

    /// Tells whether a log was written since it was last read.
    private struct Stamp: Equatable {
        let path: String
        let size: UInt64
        let modified: Date?

        init(_ log: URL) {
            path = log.path
            size = ClaudeLog.size(of: log)
            modified = (try? FileManager.default.attributesOfItem(atPath: log.path))?[.modificationDate] as? Date
        }
    }

    private static let lastEnded = OSAllocatedUnfairLock<(stamps: [Stamp], ended: [String: Date])?>(initialState: nil)

    /// The account the app loaded last, when that was after `date`.
    static func identity(in log: URL, since date: Date) -> String? {
        var last: String?
        recent(log).enumerateLines { line, _ in
            guard let loaded = ClaudeLog.identity(in: line)?.folderKey else { return }
            last = timestamp.date(from: String(line.prefix(19))).map { $0 >= date } == true ? loaded : nil
        }
        return last
    }

    private static func recent(_ log: URL, tailBytes: UInt64 = 4 * 1024 * 1024) -> String {
        func tail(_ url: URL) -> String {
            let size = ClaudeLog.size(of: url)
            return ClaudeLog.text(of: url, from: size > tailBytes ? size - tailBytes : 0)
        }
        return tail(ClaudeLog.rotated(log)) + tail(log)
    }

    /// Whether the app landed on the logout page after `offset` before it loaded any account.
    static func loggedOutSince(_ offset: UInt64, in log: URL) -> Bool {
        let text = ClaudeLog.size(of: log) >= offset ? ClaudeLog.text(of: log, from: offset) : ClaudeLog.text(of: log, from: 0)
        var loggedOut = false
        text.enumerateLines { line, stop in
            if ClaudeLog.identity(in: line) != nil {
                stop = true
            } else if line.contains(logoutMarker) {
                loggedOut = true
                stop = true
            }
        }
        return loggedOut
    }
}
