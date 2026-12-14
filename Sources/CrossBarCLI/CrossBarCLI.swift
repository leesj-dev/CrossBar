import Darwin
import Foundation
import CrossBarKit
import CrossBarSwitch

@main
struct CrossBarCLI {
    @MainActor
    static func main() async {
        do {
            let arguments = try CLIArguments.parse(Array(CommandLine.arguments.dropFirst()))
            if arguments.showHelp {
                print(help)
                return
            }

            if arguments.usage {
                let output = try await UsageCommand.run(json: arguments.json, timezone: arguments.timezone)
                print(output.stdout)
                for line in output.stderr { FileHandle.standardError.write(Data((line + "\n").utf8)) }
                return
            }

            let app = AppBundleLocator.locate()
            if arguments.showVersion {
                print(app.version.map { "crossbar \($0)" } ?? "crossbar (development build)")
                return
            }

            if arguments.refresh {
                guard let defaults = UserDefaults(suiteName: app.bundleIdentifier) else {
                    fail("Could not open the CrossBar settings domain.", code: ExitCode.nothingFetched)
                }
                let output = try await RefreshCommand.run(
                    providerID: arguments.providerID,
                    timeout: arguments.timeout,
                    defaults: defaults,
                    clock: SystemRefreshClock(),
                    source: DefaultsSnapshotSource(defaults: defaults, bundleIdentifier: app.bundleIdentifier),
                    channel: DistributedRefreshChannel(bundleIdentifier: app.bundleIdentifier)
                )
                FileHandle.standardOutput.write(output.data)
                FileHandle.standardOutput.write(Data("\n".utf8))
                if let message = output.message { FileHandle.standardError.write(Data("crossbar: \(message)\n".utf8)) }
                exit(output.code)
            }

            if arguments.switchSignIn {
                guard let defaults = UserDefaults(suiteName: app.bundleIdentifier) else {
                    fail("Could not open the CrossBar settings domain.", code: ExitCode.nothingFetched)
                }
                CFPreferencesAppSynchronize(app.bundleIdentifier as CFString)
                let output = await SwitchCommand.run(
                    target: arguments.providerID, links: SignInLinks.read(defaults),
                    engine: .live(SignInSwitcher.standard()))
                if !output.data.isEmpty {
                    FileHandle.standardOutput.write(output.data)
                    FileHandle.standardOutput.write(Data("\n".utf8))
                }
                if let message = output.message { FileHandle.standardError.write(Data("crossbar: \(message)\n".utf8)) }
                exit(output.code)
            }

            if arguments.force {
                FileHandle.standardError.write(Data("crossbar: --force does nothing; use 'crossbar refresh' to have the app refresh first\n".utf8))
            }
            guard let defaults = UserDefaults(suiteName: app.bundleIdentifier) else {
                fail("Could not open the CrossBar settings domain.", code: 4)
            }
            let result = try UsageReader.read(defaults, providerID: arguments.providerID)
            FileHandle.standardOutput.write(result.data)
            FileHandle.standardOutput.write(Data("\n".utf8))
            if !result.hasSnapshots {
                fail("nothing fetched yet; open CrossBar and add or refresh an account", code: 4)
            }
        } catch CLIError.usage(let message) {
            fail("\(message)\nRun 'crossbar --help' for usage.", code: 2)
        } catch UsageReaderError.unknownProvider(let providerID) {
            fail("Unknown provider: \(providerID)", code: 2)
        } catch {
            fail(error.localizedDescription, code: 4)
        }
    }

    private static func fail(_ message: String, code: Int32) -> Never {
        FileHandle.standardError.write(Data("crossbar: \(message)\n".utf8))
        exit(code)
    }

    private static let help = """
    Usage: crossbar [provider]
           crossbar refresh [provider] [--timeout <seconds>]
           crossbar usage [--json] [--timezone <IANA name>]
           crossbar switch [account]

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

    switch        Print which Claude and ChatGPT account Claude Code and Codex are signed in to on this
                  Mac, as crossbar.switch.v1 JSON: per account id, "active" (signed in now) and
                  "switchable" (CrossBar holds its saved sign-in). With an account id, first sign its app
                  in to that account. CrossBar saves each sign-in it sees, so an account can be switched to
                  once it was signed in on this Mac. Claude Code sessions that are running move to the new
                  account at their next token renewal; Codex is refused while a Codex CLI runs in a
                  terminal, and the Codex desktop app is quit and reopened around the switch.

    Options:
      -v, --version
      -h, --help

    Exit codes:
      0  printed (refresh: every account has a new reading)
      2  bad arguments or unknown provider
      4  nothing fetched yet
      5  refresh: CrossBar is not running or did not answer; the last reading is printed
      6  refresh: an account got no new reading before the timeout, or the app's refresh of it
         failed; the last reading is printed
      7  switch: the switch was refused or failed; the state after it is printed
    """
}
