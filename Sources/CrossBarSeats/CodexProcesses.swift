import Foundation

/// The Codex programs that use `auth.json`. Each keeps the old account's tokens and writes them back when it
/// renews them, so a change waits for them to end.
struct CodexProcesses: Equatable, Sendable {
    /// Sessions someone is working in.
    var sessions = 0
    /// `codex exec` and reviews, with or without a terminal.
    var tasks = 0
    /// `codex app-server` of an editor extension or another app.
    var servers = 0

    /// The desktop app's name now, and its older one.
    static let desktopNames = ["ChatGPT.app", "Codex.app"]

    /// Finds them by the arguments they were started with. The desktop app's own children are left out: they
    /// end with it, and it is quit as part of the change. So is `codex login` of this process (`ownPID`), which
    /// waits for the browser with a folder of its own.
    init(_ processes: [RunningProcess], ownPID: Int32 = getpid()) {
        let table = ProcessTable(processes)
        for process in processes where Self.isCodex(process) {
            guard !table.isStarted(process, by: Self.desktopNames),
                  !([process] + table.ancestors(of: process)).contains(where: { $0.parent == ownPID }) else { continue }
            // A Codex whose arguments can't be read may be anything, so it counts.
            switch process.arguments.map(Self.use) ?? .session {
            case .session: sessions += 1
            case .task: tasks += 1
            case .server: servers += 1
            case .none: break
            }
        }
    }

    /// Homebrew's `codex` is a link to a file named after the processor.
    private static func isCodex(_ process: RunningProcess) -> Bool {
        !process.names.isDisjoint(with: ["codex", "codex-aarch64-apple-darwin", "codex-x86_64-apple-darwin"])
    }

    enum Use: Equatable { case session, task, server, none }

    /// Options that take the next argument as their value and can come before the command.
    private static let optionsWithValue: Set<String> = [
        "-c", "--config", "-m", "--model", "-p", "--profile", "-s", "--sandbox", "-a", "--ask-for-approval",
        "-C", "--cd", "--add-dir", "-i", "--image", "--enable", "--disable", "--local-provider", "--remote",
        "--remote-auth-token-env"
    ]

    /// The first argument that is neither an option nor an option's value is the command. Anything unknown is
    /// taken for a session: a prompt can be given in its place, and later versions add commands.
    static func use(_ arguments: [String]) -> Use {
        var rest = arguments.dropFirst()
        while let argument = rest.popFirst() {
            if ["-h", "--help", "-V", "--version"].contains(argument) { return .none }
            // What follows `--` is a prompt.
            if argument == "--" { return .session }
            if argument.hasPrefix("-") {
                if optionsWithValue.contains(argument) { rest = rest.dropFirst() }
                continue
            }
            switch argument {
            case "exec", "e", "review": return .task
            case "app-server": return .server
            // Runs commands for another Codex and holds no sign-in.
            case "exec-server", "completion", "features", "sandbox", "help": return .none
            default: return .session
            }
        }
        return .session
    }

    /// Why a change has to wait. Nil when nothing is running. CrossBar can't quit any of these, and each could
    /// sign the old account back in.
    var refusal: String? {
        if sessions > 0 {
            return sessions + tasks == 1
                ? "A Codex session is running. Close it, then try again." : "\(sessions + tasks) Codex sessions are running. Close them, then try again."
        }
        if tasks > 0 {
            return "Codex is running a task in the background (codex exec). Wait for it to finish, then try again."
        }
        if servers > 0 {
            return "An editor or another app is using Codex. Quit it, then try again."
        }
        return nil
    }
}
