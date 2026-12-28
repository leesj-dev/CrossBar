import Foundation

struct CLIArguments: Equatable, Sendable {
    var providerID: String?
    var showHelp = false
    var showVersion = false
    var force = false
    /// `crossbar usage`: collect local history instead of reading the app's last fetch.
    var usage = false
    var json = false
    var timezone: String?
    /// `crossbar refresh`: ask the running app to refresh, wait for the new reading, then print it.
    var refresh = false
    var timeout: TimeInterval = CLIArguments.defaultRefreshTimeout
    /// `crossbar switch`: print the Claude Code and Codex sign-ins, switching first to `providerID` when given.
    var switchSignIn = false
    /// `crossbar accounts`: print which account each app is signed in to. With `app`, first change it to the
    /// account `providerID` names.
    var accounts = false
    var app: String?
    /// `--yes`: go ahead with a change that ends running Code sessions.
    var endsSessions = false
    /// `crossbar import-history`: add the history in `from`, a `sessions.db`, to CrossBar's.
    var importHistory = false
    var from: String?
    /// The file that says which account of `from` is which of CrossBar's.
    var accountsFile: String?
    var dryRun = false

    static let defaultRefreshTimeout: TimeInterval = 45
    /// Ten minutes, well past the app's own two-minute limit on one account's read.
    static let maxRefreshTimeout: TimeInterval = 600

    static func parse(_ arguments: [String]) throws -> CLIArguments {
        var parsed = CLIArguments()
        if arguments.first == "usage" { return try parseUsage(Array(arguments.dropFirst())) }
        if arguments.first == "refresh" { return try parseRefresh(Array(arguments.dropFirst())) }
        if arguments.first == "switch" { return try parseSwitch(Array(arguments.dropFirst())) }
        if arguments.first == "accounts" { return try parseAccounts(Array(arguments.dropFirst())) }
        if arguments.first == "import-history" { return try parseImportHistory(Array(arguments.dropFirst())) }
        for argument in arguments {
            switch argument {
            case "-h", "--help": parsed.showHelp = true
            case "-v", "--version": parsed.showVersion = true
            case "--force": parsed.force = true
            default:
                if argument.hasPrefix("-") {
                    throw CLIError.usage("Unknown option: \(argument)")
                }
                guard parsed.providerID == nil else {
                    throw CLIError.usage("Only one provider can be requested at a time.")
                }
                parsed.providerID = argument.lowercased()
            }
        }
        return parsed
    }

    private static func parseRefresh(_ arguments: [String]) throws -> CLIArguments {
        var parsed = CLIArguments()
        parsed.refresh = true
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "-h", "--help": parsed.showHelp = true
            case "--timeout":
                index += 1
                guard index < arguments.count, let seconds = TimeInterval(arguments[index]), seconds.isFinite,
                      seconds > 0, seconds <= maxRefreshTimeout else {
                    throw CLIError.usage("--timeout needs a number of seconds above 0 and at most \(Int(maxRefreshTimeout)).")
                }
                parsed.timeout = seconds
            default:
                if argument.hasPrefix("-") {
                    throw CLIError.usage("Unknown option: \(argument)")
                }
                guard parsed.providerID == nil else {
                    throw CLIError.usage("Only one provider can be requested at a time.")
                }
                parsed.providerID = argument.lowercased()
            }
            index += 1
        }
        return parsed
    }

    private static func parseSwitch(_ arguments: [String]) throws -> CLIArguments {
        var parsed = CLIArguments()
        parsed.switchSignIn = true
        for argument in arguments {
            switch argument {
            case "-h", "--help": parsed.showHelp = true
            default:
                if argument.hasPrefix("-") {
                    throw CLIError.usage("Unknown option: \(argument)")
                }
                guard parsed.providerID == nil else {
                    throw CLIError.usage("Only one account can be switched to at a time.")
                }
                guard argument.contains("@") else {
                    throw CLIError.usage("Name an account id, such as claude@1a2b3c4d.")
                }
                parsed.providerID = argument.lowercased()
            }
        }
        return parsed
    }

    private static func parseAccounts(_ arguments: [String]) throws -> CLIArguments {
        var parsed = CLIArguments()
        parsed.accounts = true
        var words: [String] = []
        for argument in arguments {
            switch argument {
            case "-h", "--help": parsed.showHelp = true
            case "--json": parsed.json = true
            case "--yes": parsed.endsSessions = true
            default:
                guard !argument.hasPrefix("-") else { throw CLIError.usage("Unknown option: \(argument)") }
                words.append(argument)
            }
        }
        guard !parsed.showHelp else { return parsed }
        guard let command = words.first else {
            guard !parsed.endsSessions else { throw CLIError.usage("--yes only goes with 'crossbar accounts use'.") }
            return parsed
        }
        guard command == "use" else { throw CLIError.usage("Unexpected argument: \(command)") }
        guard words.count == 3 else {
            throw CLIError.usage("Name an app and an account, such as 'crossbar accounts use claudeCode claude@1a2b3c4d'.")
        }
        guard !parsed.json else { throw CLIError.usage("--json only goes with 'crossbar accounts'.") }
        parsed.app = words[1]
        parsed.providerID = words[2].lowercased()
        return parsed
    }

    private static func parseImportHistory(_ arguments: [String]) throws -> CLIArguments {
        var parsed = CLIArguments()
        parsed.importHistory = true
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
            case "-h", "--help": parsed.showHelp = true
            case "--dry-run": parsed.dryRun = true
            case "--from": parsed.from = try file(after: argument)
            case "--accounts": parsed.accountsFile = try file(after: argument)
            default:
                throw CLIError.usage(argument.hasPrefix("-") ? "Unknown option: \(argument)" : "Unexpected argument: \(argument)")
            }
            index += 1
        }
        guard parsed.showHelp || (parsed.from != nil && parsed.accountsFile != nil) else {
            throw CLIError.usage("Name both files: 'crossbar import-history --from <sessions.db> --accounts <accounts.json>'.")
        }
        return parsed
    }

    private static func parseUsage(_ arguments: [String]) throws -> CLIArguments {
        var parsed = CLIArguments()
        parsed.usage = true
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "-h", "--help": parsed.showHelp = true
            case "--json": parsed.json = true
            case "--timezone":
                index += 1
                guard index < arguments.count, !arguments[index].hasPrefix("-") else {
                    throw CLIError.usage("--timezone needs an IANA time zone name.")
                }
                parsed.timezone = arguments[index]
            default:
                throw CLIError.usage(argument.hasPrefix("-") ? "Unknown option: \(argument)" : "Unexpected argument: \(argument)")
            }
            index += 1
        }
        return parsed
    }
}

enum CLIError: Error, Equatable {
    case usage(String)
}
