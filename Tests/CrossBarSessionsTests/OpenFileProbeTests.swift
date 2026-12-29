import XCTest
@testable import CrossBarSessions

final class OpenFileProbeTests: XCTestCase {
    /// Homebrew's `codex` is a link to a file named after the processor, and the process has that file's name.
    func test_codexIsFoundUnderItsHomebrewFileNames() throws {
        for name in ["codex", "codex-aarch64-apple-darwin", "codex-x86_64-apple-darwin"] {
            let home = TestHome()
            defer { home.tearDown() }
            let rollout = home.url.appendingPathComponent("sessions/rollout-a.jsonl")
            try FileManager.default.createDirectory(at: rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: rollout)

            // A copy of `sleep` under that name, signed again because macOS ends a copy of its own programs.
            let program = home.url.appendingPathComponent(name)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: program)
            let sign = try Process.run(URL(fileURLWithPath: "/usr/bin/codesign"), arguments: ["-f", "-s", "-", program.path])
            sign.waitUntilExit()
            XCTAssertEqual(sign.terminationStatus, 0)

            let process = Process()
            process.executableURL = program
            process.arguments = ["30"]
            process.standardInput = try FileHandle(forReadingFrom: rollout)
            try process.run()
            defer {
                process.terminate()
                process.waitUntilExit()
            }

            // Only this process, so no other program of this Mac is looked into.
            let open = OpenFileProbe.codexOpenPaths(among: [process.processIdentifier])

            // Not the only one: the child also inherits what other tests of this run have open.
            let folder = home.url.lastPathComponent
            XCTAssertTrue(open.contains { $0.hasSuffix("\(folder)/sessions/rollout-a.jsonl") }, name)
        }
    }
}
