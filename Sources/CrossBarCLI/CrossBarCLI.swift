import Darwin
import Foundation
import CrossBarKit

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

            if arguments.force {
                FileHandle.standardError.write(Data("crossbar: --force does nothing; the command prints what the app last fetched\n".utf8))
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
           crossbar usage [--json] [--timezone <IANA name>]

    Print the usage CrossBar last fetched, as crossbar.limits.v2 JSON, and exit. The app refreshes
    on its own schedule; this command never refreshes or signs in.

    provider      An account id (codex@1a2b3c4d) or a provider kind (claude, codex) for every
                  account of that kind. Omit it for every account.

    usage         Read the local Claude Code and Codex history from disk (CLAUDE_CONFIG_DIR, CODEX_HOME)
                  and print its totals, or with --json the whole report. It needs no app and no sign-in.
                  --timezone picks the zone that days are cut in (default: this Mac's zone).
                  Unlike the app's Cost card and Models tab, this output does not exclude Codex's
                  automatic-review model (codex-auto-review).

    Options:
      -v, --version
      -h, --help

    Exit codes: 0 printed, 2 bad arguments or unknown provider, 4 nothing fetched yet.
    """
}
