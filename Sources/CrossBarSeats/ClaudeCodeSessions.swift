import Foundation
import os

/// The Claude Code sessions running now, from the `<pid>.json` files Claude Code keeps in
/// `~/.claude/sessions`. The `.key` files next to them are never opened.
struct ClaudeCodeSessions: Sendable {
    struct Running: Equatable, Sendable {
        /// Sessions that use the terminal's sign-in: a terminal, the VS Code extension, or a script.
        var terminal = 0
        /// Sessions of the Claude app, which use the app's own sign-in.
        var claudeApp = 0
    }

    let folder: URL
    let processes: any ProcessList

    func running() throws -> Running {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let table = ProcessTable(try processes.all())
        var running = Running()
        for file in files where file.pathExtension == "json" {
            let session = (try? Data(contentsOf: file))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            // A home folder shared with a virtual machine can hold that machine's sessions.
            if let domain = nonEmpty(session["pidDomain"]), domain != "darwin" { continue }
            guard let pid = (session["pid"] as? NSNumber)?.int32Value ?? Int32(file.deletingPathExtension().lastPathComponent),
                  let process = table[pid], Self.started(process, matches: nonEmpty(session["procStart"])),
                  !Self.isDaemon(process) else { continue }
            // Programs started from a session of the app inherit its entrypoint, so the process has to come
            // from the app as well. A session with no entrypoint uses the terminal's sign-in.
            if nonEmpty(session["entrypoint"]) == "claude-desktop", table.isStarted(process, by: ["Claude.app"]) {
                running.claudeApp += 1
            } else {
                running.terminal += 1
            }
        }
        return running
    }

    /// A file outlives its process, whose number another program can then have. A start time that can't be
    /// compared counts as the same process, so a doubt refuses a change instead of allowing it.
    private static func started(_ process: RunningProcess, matches text: String?) -> Bool {
        guard let started = process.started, let text else { return true }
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

    /// `claude daemon run` never ends and renews the terminal's sign-in every few hours. Waiting for it would
    /// mean the account could never change; a change saves the sign-in again right before writing instead.
    private static func isDaemon(_ process: RunningProcess) -> Bool {
        process.arguments.map { Array($0.dropFirst().prefix(2)) == ["daemon", "run"] } ?? false
    }
}

/// Which Claude apps were used lately.
protocol ClaudeActivity: Sendable {
    /// The entrypoints of the sessions of the last 30 days.
    func recentEntrypoints() async -> Set<String>
}

/// Reads the start of each recent transcript in `~/.claude/projects`.
final class ClaudeTranscripts: ClaudeActivity {
    static let window: TimeInterval = 30 * 86_400
    /// The entrypoints a person starts sessions from; the others are scripts and say nothing about use.
    static let app = "claude-desktop"
    static let terminal: Set<String> = ["cli", "claude-vscode"]

    private let folder: URL
    private let now: @Sendable () -> Date
    private let cached = OSAllocatedUnfairLock<(at: Date, found: Set<String>)?>(initialState: nil)

    init(folder: URL, now: @escaping @Sendable () -> Date) {
        self.folder = folder
        self.now = now
    }

    func recentEntrypoints() async -> Set<String> {
        let now = now()
        // Which apps are used changes over days, and there can be thousands of transcripts.
        if let cached = cached.withLock({ $0 }), now.timeIntervalSince(cached.at) < 3600 { return cached.found }
        var found: Set<String> = []
        for file in recentFiles(since: now.addingTimeInterval(-Self.window)) {
            guard let handle = try? FileHandle(forReadingFrom: file) else { continue }
            defer { try? handle.close() }
            guard let head = try? handle.read(upToCount: 64 * 1024),
                  let match = String(decoding: head, as: UTF8.self).firstMatch(of: /"entrypoint":"([^"]+)"/) else { continue }
            found.insert(String(match.1))
            if found.contains(Self.app), !found.isDisjoint(with: Self.terminal) { break }
        }
        let result = found
        cached.withLock { $0 = (now, result) }
        return result
    }

    private func recentFiles(since start: Date) -> [URL] {
        let fm = FileManager.default
        let projects = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return projects.flatMap { project in
            ((try? fm.contentsOfDirectory(at: project, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
                .filter { $0.pathExtension == "jsonl" }
                .compactMap { file -> (URL, Date)? in
                    guard let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                          date >= start else { return nil }
                    return (file, date)
                }
        }.sorted { $0.1 > $1.1 }.map(\.0)
    }
}
