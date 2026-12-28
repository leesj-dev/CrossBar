import CrossBarKit
import CrossBarServer
import Darwin
import Foundation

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

            if arguments.importHistory, let from = arguments.from, let accounts = arguments.accountsFile {
                print(try ImportHistoryCommand.run(
                    from: from, accounts: accounts, dryRun: arguments.dryRun, app: app))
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
                    lastReport: { lastReport(defaults, app) }, clock: SystemRefreshClock(),
                    channel: DistributedSeatsChannel(bundleIdentifier: app.bundleIdentifier))
                if !output.data.isEmpty {
                    FileHandle.standardOutput.write(output.data)
                    FileHandle.standardOutput.write(Data("\n".utf8))
                }
                if let message = output.message { FileHandle.standardError.write(Data("crossbar: \(message)\n".utf8)) }
                exit(output.code)
            }

            if arguments.accounts {
                guard let defaults = UserDefaults(suiteName: app.bundleIdentifier) else {
                    fail("Could not open the CrossBar settings domain.", code: ExitCode.nothingFetched)
                }
                CFPreferencesAppSynchronize(app.bundleIdentifier as CFString)
                let accounts = AccountDirectory.read(defaults)
                let channel = DistributedSeatsChannel(bundleIdentifier: app.bundleIdentifier)
                let output = if let name = arguments.app, let account = arguments.providerID {
                    try await AccountsCommand.use(
                        app: name, account: account, endsSessions: arguments.endsSessions, accounts: accounts,
                        clock: SystemRefreshClock(), channel: channel)
                } else {
                    await AccountsCommand.list(
                        json: arguments.json, accounts: accounts, macID: AccountDirectory.macID(defaults),
                        lastReport: { lastReport(defaults, app) }, clock: SystemRefreshClock(), channel: channel)
                }
                if !output.text.isEmpty { print(output.text) }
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
        } catch let error as HistoryImportError {
            fail(error.message, code: ExitCode.changeFailed)
        } catch UsageReaderError.unknownProvider(let providerID) {
            fail("Unknown provider: \(providerID)", code: 2)
        } catch {
            fail(error.localizedDescription, code: 4)
        }
    }

    /// The state the app saved last, reread from disk.
    private static func lastReport(_ defaults: UserDefaults, _ app: AppBundleLocator) -> SeatsReport? {
        CFPreferencesAppSynchronize(app.bundleIdentifier as CFString)
        return SeatsReport.published(in: defaults)
    }

    private static func fail(_ message: String, code: Int32) -> Never {
        FileHandle.standardError.write(Data("crossbar: \(message)\n".utf8))
        exit(code)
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
