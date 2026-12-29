import CrossBarAccounts
import CrossBarServer
import Darwin
import Foundation

@main
struct CrossBarCLI {
    @MainActor
    static func main() async {
        do {
            switch try CLICommand.parse(Array(CommandLine.arguments.dropFirst())) {
            case .help:
                print(help)

            case .usage(let json, let timeZone):
                print(try await UsageCommand.run(json: json, timezone: timeZone))

            case .version:
                let app = AppBundleLocator.locate()
                print(app.version.map { "crossbar \($0)" } ?? "crossbar (development build)")

            case .importHistory(let from, let accounts, let dryRun):
                print(try ImportHistoryCommand.run(
                    from: from, accounts: accounts, dryRun: dryRun, app: AppBundleLocator.locate()))

            case .refresh(let provider, let timeout):
                let app = AppBundleLocator.locate()
                let defaults = settings(of: app)
                let output = try await RefreshCommand.run(
                    provider: provider,
                    timeout: timeout,
                    defaults: defaults,
                    clock: SystemRefreshClock(),
                    source: DefaultsSnapshotSource(defaults: defaults, bundleIdentifier: app.bundleIdentifier),
                    channel: DistributedRefreshChannel(bundleIdentifier: app.bundleIdentifier)
                )
                finish(output.data, message: output.message, code: output.code)

            case .switchSignIn(let account):
                let app = AppBundleLocator.locate()
                let defaults = settings(of: app)
                CFPreferencesAppSynchronize(app.bundleIdentifier as CFString)
                let output = await SwitchCommand.run(
                    target: account, links: SignInLinks.read(defaults),
                    lastReport: { lastReport(defaults, app) }, clock: SystemRefreshClock(),
                    channel: DistributedSeatsChannel(bundleIdentifier: app.bundleIdentifier))
                finish(output.data, message: output.message, code: output.code)

            case .accounts(let json):
                let app = AppBundleLocator.locate()
                let defaults = settings(of: app)
                CFPreferencesAppSynchronize(app.bundleIdentifier as CFString)
                let output = await AccountsCommand.list(
                    json: json, accounts: AccountDirectory.read(defaults), macID: AccountDirectory.macID(defaults),
                    lastReport: { lastReport(defaults, app) }, clock: SystemRefreshClock(),
                    channel: DistributedSeatsChannel(bundleIdentifier: app.bundleIdentifier))
                finish(Data(output.text.utf8), message: output.message, code: output.code)

            case .useAccount(let name, let account, let endsSessions):
                let app = AppBundleLocator.locate()
                let defaults = settings(of: app)
                CFPreferencesAppSynchronize(app.bundleIdentifier as CFString)
                let output = try await AccountsCommand.use(
                    app: name, account: account, endsSessions: endsSessions, accounts: AccountDirectory.read(defaults),
                    clock: SystemRefreshClock(), channel: DistributedSeatsChannel(bundleIdentifier: app.bundleIdentifier))
                finish(Data(output.text.utf8), message: output.message, code: output.code)

            case .limits(let provider, let force):
                let app = AppBundleLocator.locate()
                if force {
                    FileHandle.standardError.write(Data("crossbar: --force does nothing; use 'crossbar refresh' to have the app refresh first\n".utf8))
                }
                let result = try UsageReader.read(settings(of: app), token: provider)
                finish(result.data,
                       message: result.hasSnapshots ? nil : "nothing fetched yet; open CrossBar and add or refresh an account",
                       code: result.hasSnapshots ? ExitCode.printed : ExitCode.nothingFetched)
            }
        } catch CLIError.usage(let message) {
            fail("\(message)\nRun 'crossbar --help' for usage.", code: ExitCode.badArguments)
        } catch let error as HistoryImportError {
            fail(error.message, code: ExitCode.changeFailed)
        } catch UsageReaderError.unknownProvider(let provider) {
            fail("Unknown provider: \(provider)", code: ExitCode.badArguments)
        } catch {
            fail(error.localizedDescription, code: ExitCode.nothingFetched)
        }
    }

    private static func settings(of app: AppBundleLocator) -> UserDefaults {
        guard let defaults = UserDefaults(suiteName: app.bundleIdentifier) else {
            fail("Could not open the CrossBar settings domain.", code: ExitCode.nothingFetched)
        }
        return defaults
    }

    /// Prints a command's answer, then why it falls short when it does, and exits.
    private static func finish(_ output: Data, message: String?, code: Int32) -> Never {
        if !output.isEmpty {
            FileHandle.standardOutput.write(output)
            FileHandle.standardOutput.write(Data("\n".utf8))
        }
        if let message { fail(message, code: code) }
        exit(code)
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
