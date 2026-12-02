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

    static func parse(_ arguments: [String]) throws -> CLIArguments {
        var parsed = CLIArguments()
        if arguments.first == "usage" { return try parseUsage(Array(arguments.dropFirst())) }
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
