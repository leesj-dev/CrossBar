import Foundation

/// Where `crossbar-server` is, and how it is started.
public struct ServerProgram: Sendable {
    static let executableName = "crossbar-server"

    /// Looked up at every start, because an update replaces the app.
    var locate: @Sendable () -> URL?
    public let dataFolder: URL

    public init(locate: @escaping @Sendable () -> URL?, dataFolder: URL) {
        self.locate = locate
        self.dataFolder = dataFolder
    }

    /// The server of this copy of CrossBar. The development and the released app each have a data folder of their
    /// own. It stops a test that reaches it: a test must never open the real history.
    public static func live() -> ServerProgram {
        requireRealUse()
        return ServerProgram(
            locate: { locate(environment: ProcessInfo.processInfo.environment, program: Bundle.main.executableURL) },
            dataFolder: URL.applicationSupportDirectory
                .appendingPathComponent(Bundle.main.bundleIdentifier ?? "io.github.leesj-dev.crossbar.dev", isDirectory: true)
                .appendingPathComponent("Server", isDirectory: true))
    }

    /// Beside this program, in its app's Helpers folder, or in the checkout it was built from.
    static func locate(environment: [String: String], program: URL?) -> URL? {
        var candidates: [URL] = []
        if let path = environment["CROSSBAR_SERVER"], !path.isEmpty { candidates.append(URL(fileURLWithPath: path)) }
        if let folder = program?.resolvingSymlinksInPath().deletingLastPathComponent() {
            candidates.append(folder.appendingPathComponent(executableName))
            candidates.append(folder.deletingLastPathComponent().appendingPathComponent("Helpers/\(executableName)"))
            var parent = folder
            while parent.path != "/" {
                candidates.append(parent.appendingPathComponent("server/target/release/\(executableName)"))
                parent.deleteLastPathComponent()
            }
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static let environment = [
        "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(), "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"
    ]

    func run(_ program: URL) throws -> any ProgramRun {
        try PipedProgram(program, ["run", "--data-dir", dataFolder.path], environment: Self.environment, readsOutput: true)
    }
}

func requireRealUse() {
    precondition(NSClassFromString("XCTestCase") == nil, "Tests must not reach this Mac's real history or Tailscale.")
}
