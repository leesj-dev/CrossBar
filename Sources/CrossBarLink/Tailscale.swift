import CrossBarSeats
import Foundation

/// The Tailscale commands CrossBar uses. It only ever adds one entry of its own, for as long as it runs, and never
/// changes or removes what this Mac already publishes.
protocol TailscaleCommands: Sendable {
    /// Nil when Tailscale isn't installed.
    func find() -> URL?
    /// Nil when it doesn't answer.
    func status(_ program: URL) async -> TailscaleStatus?
    func services(_ program: URL) async -> TailscaleServices?
    func serve(_ program: URL, port: Int, target: String) throws -> any ProgramRun
}

public struct Tailscale: TailscaleCommands {
    /// The apps that can be installed, and where they are.
    public static let bundleIdentifiers = ["io.tailscale.ipn.macsys", "io.tailscale.ipn.macos"]

    let apps: @Sendable () -> [URL]
    let folders: [URL]

    /// Only the app may make one: tests must not publish anything on this Mac.
    public static func live(apps: @escaping @Sendable () -> [URL]) -> Tailscale {
        requireRealUse()
        return Tailscale(
            apps: apps, folders: [URL(fileURLWithPath: "/opt/homebrew/bin"), URL(fileURLWithPath: "/usr/local/bin")])
    }

    func find() -> URL? {
        (apps().map { $0.appendingPathComponent("Contents/MacOS/Tailscale") } + folders.map { $0.appendingPathComponent("tailscale") })
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    func status(_ program: URL) async -> TailscaleStatus? { await read(program, ["status", "--json", "--peers=false"]) }

    func services(_ program: URL) async -> TailscaleServices? { await read(program, ["serve", "status", "--json"]) }

    func serve(_ program: URL, port: Int, target: String) throws -> any ProgramRun {
        try Self.hold(program, ["serve", "--https=\(port)", target], environment: Self.environment)
    }

    /// `TAILSCALE_BE_CLI`: without it the program in the app's bundle starts as the app.
    static let environment = [
        "HOME": NSHomeDirectory(), "USER": NSUserName(), "TMPDIR": NSTemporaryDirectory(), "PATH": "/usr/bin:/bin",
        "TAILSCALE_BE_CLI": "1"
    ]

    private func read<Answer: Decodable>(_ program: URL, _ arguments: [String]) async -> Answer? {
        // A file rather than a pipe, which nothing would empty while the command runs.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("crossbar-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let output = try? FileHandle(forWritingTo: file) else { return nil }
        defer {
            try? output.close()
            try? FileManager.default.removeItem(at: file)
        }
        let status = try? await runProgram(
            program, arguments, environment: Self.environment, output: output, limit: .seconds(5), grace: .milliseconds(200))
        guard status == 0, let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(Answer.self, from: data)
    }

    /// Runs a command that doesn't watch its input so that it ends with the app all the same: a shell holds the
    /// pipe and ends the command when the pipe closes. End it only that way. A signal would end the shell alone.
    static func hold(_ program: URL, _ arguments: [String], environment: [String: String]) throws -> any ProgramRun {
        let script = """
            exec 3<&0
            "$@" </dev/null 3<&- & c=$!
            ( read -r _ <&3; kill "$c" ) 2>/dev/null & w=$!
            wait "$c"; s=$?
            kill "$w" 2>/dev/null
            exit "$s"
            """
        return try PipedProgram(
            URL(fileURLWithPath: "/bin/sh"), ["-c", script, "sh", program.path] + arguments, environment: environment,
            readsOutput: false)
    }
}
