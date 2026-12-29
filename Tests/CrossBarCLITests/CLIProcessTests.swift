import XCTest
@testable import CrossBarAccounts

/// What scripts see of the command line tool: its help, and how it refuses arguments. Every run here ends before the
/// app's settings are opened.
final class CLIProcessTests: XCTestCase {
    private func run(_ arguments: [String]) throws -> (stdout: String, stderr: String, status: Int32) {
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let process = Process()
        process.executableURL = products.appendingPathComponent("crossbar-cli")
        process.arguments = arguments
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let stdout = output.fileHandleForReading.readDataToEndOfFile()
        let stderr = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (String(decoding: stdout, as: UTF8.self), String(decoding: stderr, as: UTF8.self), process.terminationStatus)
    }

    func testEveryCommandPrintsTheHelp() throws {
        for arguments in [["--help"], ["-h"], ["-v", "-h"], ["claude", "--help"], ["refresh", "--help"], ["usage", "-h"],
                          ["accounts", "--help"], ["accounts", "use", "-h"], ["switch", "--help"], ["import-history", "-h"]] {
            let result = try run(arguments)
            XCTAssertEqual(result.stdout, Self.help, "\(arguments)")
            XCTAssertEqual(result.stderr, "", "\(arguments)")
            XCTAssertEqual(result.status, 0, "\(arguments)")
        }
    }

    func testWrongArgumentsSayWhyAndExitWithTwo() throws {
        let cases: [([String], String)] = [
            (["--json"], "Unknown option: --json"),
            (["claude", "codex"], "Only one provider can be requested at a time."),
            (["refresh", "--force"], "Unknown option: --force"),
            (["refresh", "claude", "codex"], "Only one provider can be requested at a time."),
            (["refresh", "--timeout"], "--timeout needs a number of seconds above 0 and at most 600."),
            (["refresh", "--timeout", "601"], "--timeout needs a number of seconds above 0 and at most 600."),
            (["refresh", "-h", "--bogus"], "Unknown option: --bogus"),
            (["usage", "claude"], "Unexpected argument: claude"),
            (["usage", "--force"], "Unknown option: --force"),
            (["usage", "--timezone", "--json"], "--timezone needs an IANA time zone name."),
            (["usage", "--timezone", "Not/AZone"], "Unknown time zone: Not/AZone"),
            (["switch", "claude"], "Name an account id, such as claude@1a2b3c4d."),
            (["switch", "a@1", "b@2"], "Only one account can be switched to at a time."),
            (["switch", "--json"], "Unknown option: --json"),
            (["accounts", "--bogus"], "Unknown option: --bogus"),
            (["accounts", "list"], "Unexpected argument: list"),
            (["accounts", "--yes"], "--yes only goes with 'crossbar accounts use'."),
            (["accounts", "use", "codex"],
             "Name an app and an account, such as 'crossbar accounts use claudeCode claude@1a2b3c4d'."),
            (["accounts", "use", "codex", "codex@1", "--json"], "--json only goes with 'crossbar accounts'."),
            (["import-history"], "Name both files: 'crossbar import-history --from <sessions.db> --accounts <accounts.json>'."),
            (["import-history", "--from"], "--from needs a file."),
            (["import-history", "--accounts", "-x"], "--accounts needs a file."),
            (["import-history", "extra"], "Unexpected argument: extra"),
            (["import-history", "--force"], "Unknown option: --force")
        ]
        for (arguments, message) in cases {
            let result = try run(arguments)
            XCTAssertEqual(result.stderr, "crossbar: \(message)\nRun 'crossbar --help' for usage.\n", "\(arguments)")
            XCTAssertEqual(result.stdout, "", "\(arguments)")
            XCTAssertEqual(result.status, 2, "\(arguments)")
        }
    }

    private static let help = """
    Usage: crossbar [provider]
           crossbar refresh [provider] [--timeout <seconds>]
           crossbar usage [--json] [--timezone <IANA name>]
           crossbar accounts [--json]
           crossbar accounts use <app> <account> [--yes]
           crossbar switch [account]
           crossbar import-history --from <sessions.db> --accounts <accounts.json> [--dry-run]

    Print the usage CrossBar last fetched, as crossbar.limits.v2 JSON, and exit. The app refreshes
    on its own schedule; this command never refreshes or signs in.

    provider      An account id (codex@1a2b3c4d) or a provider kind (claude, codex) for every
                  account of that kind. Omit it for every account.

    refresh       Ask the running CrossBar app to refresh these accounts now, as its Refresh button
                  would (Antigravity through its CLI included), wait until each has a reading newer
                  than the request, then print them as above. The command itself reads no sign-in
                  and calls no provider. A request for an account the app is already refreshing on
                  request waits for that refresh instead of starting another.
                  --timeout is how long to wait, in seconds (default 45, at most 600).

    usage         Read the local Claude Code and Codex history from disk (CLAUDE_CONFIG_DIR, CODEX_HOME)
                  and print its totals, or with --json the whole report. It needs no app and no sign-in.
                  --timezone picks the zone that days are cut in (default: this Mac's zone).
                  Unlike the app's Cost card and Models tab, this output does not exclude Codex's
                  automatic-review model (codex-auto-review).

    accounts      Ask the running CrossBar app which account each app on this Mac is signed in to and
                  which it can change to, and print it with the id and key of every account in
                  CrossBar. A key is the same for one account on every Mac.

    accounts use  Change one app to an account, named by its id or key. The apps are claudeApp,
                  claudeCode, codex and antigravity. An app can change to an account once it was
                  signed in to it on this Mac, because CrossBar puts back the sign-in it saved then.
                  An app that is open is quit and reopened, except Claude Code, which refuses while
                  its own sessions run. --yes goes ahead when that ends Code sessions in Claude Desktop.

    switch        The older form of 'accounts', kept for programs that use it. Print which Claude and
                  ChatGPT account Claude Code, Claude Desktop and Codex are signed in to on this Mac, as
                  crossbar.switch.v1 JSON: per account id, "active" (signed in now) and "switchable"
                  (CrossBar holds its saved sign-in). With an account id, first change every app of its
                  kind to that account; an app that refuses doesn't stop the others. While CrossBar is
                  closed, print the last state it saved, with nothing switchable.

    import-history
                  Add the limit history of another program, kept in <sessions.db>, to the history of the
                  CrossBar app this command belongs to. <accounts.json> says which of its accounts is which
                  of CrossBar's. --dry-run prints what would be added and changes nothing.

    Options:
      -v, --version
      -h, --help

    Exit codes:
      0  printed (refresh: every account has a new reading)
      2  bad arguments or unknown provider
      4  nothing fetched yet
      5  refresh, accounts: CrossBar is not running or did not answer; the last reading or state is
         printed, and nothing was changed
      6  refresh: an account got no new reading before the timeout, or the app's refresh of it
         failed; the last reading is printed
         accounts use: CrossBar has not finished the change yet
      7  accounts use, switch: the change was refused or failed; switch prints the state after it
         import-history: nothing could be imported

    """
}
