import CrossBarSessions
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

    private static let unreadable = SeatError("CrossBar couldn't check Claude Code sessions. Try again.")

    func running() throws -> Running {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        } catch CocoaError.fileReadNoSuchFile {
            files = []
        } catch {
            throw Self.unreadable
        }
        let table = ProcessTable(try processes.all())
        var running = Running()
        for file in files where file.pathExtension == "json" {
            let filePID = Int32(file.deletingPathExtension().lastPathComponent)
            guard let data = try? Data(contentsOf: file),
                  let session = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                if let filePID, let process = table[filePID], !Self.isDaemon(process) { throw Self.unreadable }
                continue
            }
            // A start time that can't be compared counts, so a doubt refuses a change instead of allowing it.
            guard let pid = (session["pid"] as? NSNumber)?.int32Value ?? filePID,
                  let process = table[pid], claudeSession(session, canBelongToProcessStartedAt: process.started),
                  !Self.isDaemon(process) else { continue }
            // Programs started from a session of the app inherit its entrypoint, so the process has to come
            // from the app as well. A session with no entrypoint uses the terminal's sign-in.
            if nonEmpty(session["entrypoint"]) == "claude-desktop", table.isStarted(process, by: ["Claude.app"]) {
                running.claudeApp += 1
            } else if nonEmpty(session["entrypoint"]) == "claude-desktop",
                      table.ancestors(of: process).contains(where: { $0.executable.isEmpty }) {
                // It may be the app's, and a change would end it without having counted it.
                throw Self.unreadable
            } else {
                running.terminal += 1
            }
        }
        return running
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
