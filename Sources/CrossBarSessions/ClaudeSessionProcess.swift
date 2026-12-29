import Foundation

/// Whether a Claude Code `<pid>.json` file can be about the process of this Mac that has its number now, which
/// began at `started`.
package func claudeSession(_ session: [String: Any], canBelongToProcessStartedAt started: Date?) -> Bool {
    // A home folder shared with a virtual machine can hold that machine's sessions.
    if let domain = session["pidDomain"] as? String, !domain.isEmpty, domain != "darwin" { return false }
    // A file outlives its process, whose number another program can then have. A start time that can't be
    // compared counts as the same process.
    guard let started, let text = session["procStart"] as? String, !text.isEmpty else { return true }
    // Claude Code writes the time in UTC. The local time is accepted in case that changes.
    let dates = [TimeZone(identifier: "UTC")!, .current].compactMap { zone -> Date? in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        return formatter.date(from: text.split(separator: " ").joined(separator: " "))
    }
    return dates.isEmpty || dates.contains { abs($0.timeIntervalSince(started)) < 2 }
}
