import Foundation

/// One command of the tool, with only that command's options.
enum CLICommand: Equatable, Sendable {
    case help
    case version
    /// `force` does nothing; 0.7 accepted it.
    case limits(provider: String?, force: Bool)
    /// `crossbar refresh`: ask the running app to refresh, wait for the new reading, then print it.
    case refresh(provider: String?, timeout: TimeInterval)
    /// `crossbar usage`: collect local history instead of reading the app's last fetch.
    case usage(json: Bool, timeZone: String?)
    /// `crossbar accounts`: print which account each app is signed in to.
    case accounts(json: Bool)
    /// `crossbar accounts use`: change `app` to `account`. `endsSessions` (`--yes`) goes ahead with a change that
    /// ends running Code sessions.
    case useAccount(app: String, account: String, endsSessions: Bool)
    /// `crossbar switch`: print the Claude Code and Codex sign-ins, switching first to `account` when given.
    case switchSignIn(account: String?)
    /// `crossbar import-history`: add the history in `from`, a `sessions.db`, to CrossBar's. `accounts` is the file
    /// that says which account of `from` is which of CrossBar's.
    case importHistory(from: String, accounts: String, dryRun: Bool)

    static let defaultRefreshTimeout: TimeInterval = 45
    /// Ten minutes, well past the app's own two-minute limit on one account's read.
    static let maxRefreshTimeout: TimeInterval = 600

    static func parse(_ arguments: [String]) throws -> CLICommand {
        let options = Array(arguments.dropFirst())
        return switch arguments.first {
        case "usage": try parseUsage(options)
        case "refresh": try parseRefresh(options)
        case "switch": try parseSwitch(options)
        case "accounts": try parseAccounts(options)
        case "import-history": try parseImportHistory(options)
        default: try parseLimits(arguments)
        }
    }

    private static func parseLimits(_ arguments: [String]) throws -> CLICommand {
        var provider: String?
        var help = false, version = false, force = false
        for argument in arguments {
            switch argument {
            case "-h", "--help": help = true
            case "-v", "--version": version = true
            case "--force": force = true
            default:
                if argument.hasPrefix("-") {
                    throw CLIError.usage("Unknown option: \(argument)")
                }
                guard provider == nil else {
                    throw CLIError.usage("Only one provider can be requested at a time.")
                }
                provider = argument.lowercased()
            }
        }
        if help { return .help }
        return version ? .version : .limits(provider: provider, force: force)
    }

    private static func parseRefresh(_ arguments: [String]) throws -> CLICommand {
        var provider: String?
        var timeout = defaultRefreshTimeout
        var help = false
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "-h", "--help": help = true
            case "--timeout":
                index += 1
                guard index < arguments.count, let seconds = TimeInterval(arguments[index]), seconds.isFinite,
                      seconds > 0, seconds <= maxRefreshTimeout else {
                    throw CLIError.usage("--timeout needs a number of seconds above 0 and at most \(Int(maxRefreshTimeout)).")
                }
                timeout = seconds
            default:
                if argument.hasPrefix("-") {
                    throw CLIError.usage("Unknown option: \(argument)")
                }
                guard provider == nil else {
                    throw CLIError.usage("Only one provider can be requested at a time.")
                }
                provider = argument.lowercased()
            }
            index += 1
        }
        return help ? .help : .refresh(provider: provider, timeout: timeout)
    }

    private static func parseSwitch(_ arguments: [String]) throws -> CLICommand {
        var account: String?
        var help = false
        for argument in arguments {
            switch argument {
            case "-h", "--help": help = true
            default:
                if argument.hasPrefix("-") {
                    throw CLIError.usage("Unknown option: \(argument)")
                }
                guard account == nil else {
                    throw CLIError.usage("Only one account can be switched to at a time.")
                }
                guard argument.contains("@") else {
                    throw CLIError.usage("Name an account id, such as claude@1a2b3c4d.")
                }
                account = argument.lowercased()
            }
        }
        return help ? .help : .switchSignIn(account: account)
    }

    private static func parseAccounts(_ arguments: [String]) throws -> CLICommand {
        var words: [String] = []
        var help = false, json = false, endsSessions = false
        for argument in arguments {
            switch argument {
            case "-h", "--help": help = true
            case "--json": json = true
            case "--yes": endsSessions = true
            default:
                guard !argument.hasPrefix("-") else { throw CLIError.usage("Unknown option: \(argument)") }
                words.append(argument)
            }
        }
        guard !help else { return .help }
        guard let command = words.first else {
            guard !endsSessions else { throw CLIError.usage("--yes only goes with 'crossbar accounts use'.") }
            return .accounts(json: json)
        }
        guard command == "use" else { throw CLIError.usage("Unexpected argument: \(command)") }
        guard words.count == 3 else {
            throw CLIError.usage("Name an app and an account, such as 'crossbar accounts use claudeCode claude@1a2b3c4d'.")
        }
        guard !json else { throw CLIError.usage("--json only goes with 'crossbar accounts'.") }
        return .useAccount(app: words[1], account: words[2].lowercased(), endsSessions: endsSessions)
    }

    private static func parseImportHistory(_ arguments: [String]) throws -> CLICommand {
        var from: String?, accounts: String?
        var help = false, dryRun = false
        var index = 0
        func file(after option: String) throws -> String {
            index += 1
            guard index < arguments.count, !arguments[index].isEmpty, !arguments[index].hasPrefix("-") else {
                throw CLIError.usage("\(option) needs a file.")
            }
            return arguments[index]
        }
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "-h", "--help": help = true
            case "--dry-run": dryRun = true
            case "--from": from = try file(after: argument)
            case "--accounts": accounts = try file(after: argument)
            default:
                throw CLIError.usage(argument.hasPrefix("-") ? "Unknown option: \(argument)" : "Unexpected argument: \(argument)")
            }
            index += 1
        }
        if help { return .help }
        guard let from, let accounts else {
            throw CLIError.usage("Name both files: 'crossbar import-history --from <sessions.db> --accounts <accounts.json>'.")
        }
        return .importHistory(from: from, accounts: accounts, dryRun: dryRun)
    }

    private static func parseUsage(_ arguments: [String]) throws -> CLICommand {
        var timeZone: String?
        var help = false, json = false
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "-h", "--help": help = true
            case "--json": json = true
            case "--timezone":
                index += 1
                guard index < arguments.count, !arguments[index].hasPrefix("-") else {
                    throw CLIError.usage("--timezone needs an IANA time zone name.")
                }
                timeZone = arguments[index]
            default:
                throw CLIError.usage(argument.hasPrefix("-") ? "Unknown option: \(argument)" : "Unexpected argument: \(argument)")
            }
            index += 1
        }
        return help ? .help : .usage(json: json, timeZone: timeZone)
    }
}

enum CLIError: Error, Equatable {
    case usage(String)
}
