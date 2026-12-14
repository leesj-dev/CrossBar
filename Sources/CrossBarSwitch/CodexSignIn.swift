import AppKit
import Foundation

public struct CodexPaths: Sendable, Equatable {
    public let home: URL

    public init(home: URL) { self.home = home }

    public var authFile: URL { home.appendingPathComponent("auth.json") }

    /// `CODEX_HOME` wins when it is not empty, otherwise `~/.codex`.
    public static func standard(environment: [String: String], home: URL) -> CodexPaths {
        if let value = environment["CODEX_HOME"], !value.isEmpty {
            return CodexPaths(home: URL(fileURLWithPath: value, isDirectory: true))
        }
        return CodexPaths(home: home.appendingPathComponent(".codex", isDirectory: true))
    }
}

/// `auth.json` as read from disk. `raw` is kept byte for byte so a restore never drops fields CrossBar
/// does not know.
struct CodexAuth: Equatable, Sendable {
    let raw: Data
    /// `chatgpt_account_id/email`, as CrossBar names a ChatGPT account. Nil for an API key sign-in, which
    /// names no account.
    let identity: String?

    static func parse(_ data: Data) throws -> CodexAuth {
        let unknown = SwitchError("Codex's sign-in file is not in a shape CrossBar knows. Nothing was changed.")
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw unknown }
        let tokens = root["tokens"] as? [String: Any]
        let idToken = tokens?["id_token"] as? String
        // JSON null is not a string, so it does not count as an API key.
        let apiKey = (root["OPENAI_API_KEY"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard idToken != nil || apiKey != nil else { throw unknown }

        func text(_ value: Any?) -> String? { (value as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let claims = idToken.map(jwtClaims) ?? [:]
        let auth = claims["https://api.openai.com/auth"] as? [String: Any]
        let accountID = text(auth?["chatgpt_account_id"]) ?? text(tokens?["account_id"])
        let email = text(claims["email"])
        let identity = accountID.flatMap { id in email.map { "\(id)/\($0)" } }
        return CodexAuth(raw: data, identity: identity)
    }

    /// A malformed token yields no claims.
    private static func jwtClaims(_ token: String) -> [String: Any] {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return [:] }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let payload = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return [:] }
        return json
    }
}

/// A desktop app that a switch has to quit and reopen.
protocol ManagedApp: Sendable {
    func isRunning() async -> Bool
    /// Asks the app to quit normally. It may refuse, for example while a dialog is showing.
    func requestQuit() async
    func open() async throws
}

struct RunningAppControl: ManagedApp {
    let bundleIdentifier: String
    let fallbackPath: String

    /// The Codex desktop app reads the same `auth.json` and writes its renewed tokens back to it.
    static let codexDesktop = RunningAppControl(bundleIdentifier: "com.openai.codex", fallbackPath: "/Applications/Codex.app")

    func isRunning() async -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).contains { !$0.isTerminated }
    }

    func requestQuit() async {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier) { app.terminate() }
    }

    func open() async throws {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
            ?? URL(fileURLWithPath: fallbackPath)
        try await Self.launch(url)
    }

    @MainActor private static func launch(_ url: URL) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }
}

enum CodexProcesses {
    /// Counts Codex CLI sessions running in a terminal. `psOutput` has one `pid tty command` line per process.
    /// A CLI that is still running keeps the old account's tokens and writes them back when it renews them,
    /// so a switch has to wait for it.
    static func interactiveCLICount(psOutput: String, ownPID: Int32) -> Int {
        psOutput.split(whereSeparator: \.isNewline).reduce(0) { total, line in
            let fields = line.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            guard fields.count == 3, let pid = Int32(fields[0]) else { return total }
            let tty = fields[1], command = String(fields[2])
            guard pid != ownPID, tty != "??", tty != "?" else { return total }
            guard let program = command.split(separator: " ", maxSplits: 1).first,
                  program == "codex" || program.hasSuffix("/codex") else { return total }
            let lowered = command.lowercased()
            if lowered.contains("codex app-server") { return total }
            if [".antigravity", "openai.chatgpt", ".vscode"].contains(where: lowered.contains) { return total }
            return total + 1
        }
    }

    /// If `ps` cannot run the answer is 1, so a switch is refused rather than risking a running CLI.
    static func liveInteractiveCLICount() -> Int {
        guard let result = try? runTool("/bin/ps", ["-axo", "pid=,tty=,command="]), result.status == 0 else { return 1 }
        return interactiveCLICount(psOutput: String(decoding: result.stdout, as: UTF8.self), ownPID: getpid())
    }
}

/// Reads and replaces Codex's `auth.json`, quitting and reopening the Codex desktop app around the write.
struct CodexSignIn: Sendable {
    let paths: CodexPaths
    let desktop: any ManagedApp
    let cliCount: @Sendable () async -> Int
    var quitTimeout: Duration = .seconds(30)
    var poll: Duration = .milliseconds(250)

    /// Nil when Codex is signed out.
    func current() throws -> CodexAuth? {
        guard FileManager.default.fileExists(atPath: paths.authFile.path) else { return nil }
        guard let data = try? Data(contentsOf: paths.authFile) else {
            throw SwitchError("Codex's sign-in file could not be read. Nothing was changed.")
        }
        return try CodexAuth.parse(data)
    }

    func refuseWhileCLIRuns() async throws {
        let count = await cliCount()
        guard count > 0 else { return }
        throw SwitchError(count == 1
            ? "Close the Codex session running in a terminal first. CrossBar can't quit it, and it would sign the old account back in."
            : "Close the \(count) Codex sessions running in terminals first. CrossBar can't quit them, and they would sign the old account back in.")
    }

    /// Returns whether the desktop app was running (and is now closed).
    func quitDesktop() async throws -> Bool {
        guard await desktop.isRunning() else { return false }
        await desktop.requestQuit()
        let desktop = self.desktop
        let deadline = ContinuousClock.now + quitTimeout
        while await desktop.isRunning() {
            guard ContinuousClock.now < deadline, !Task.isCancelled else {
                throw SwitchError("Codex stayed open, so nothing was changed. Close any dialog Codex is showing, then try again.")
            }
            try? await Task.sleep(for: poll)
        }
        return true
    }

    /// Writes `target` and reads it back; anything that goes wrong after the write starts puts `previous` back.
    func write(_ target: CodexAuth, previous: CodexAuth?) throws {
        do {
            try replaceAtomically(target.raw, at: paths.authFile, mode: 0o600)
            guard (try? current())?.identity == target.identity else {
                throw SwitchError("Codex's sign-in file did not take the new account. The previous sign-in was put back.")
            }
        } catch {
            if let previous {
                try? replaceAtomically(previous.raw, at: paths.authFile, mode: 0o600)
            }
            throw error
        }
    }
}
