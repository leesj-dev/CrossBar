import Foundation

/// How much the app writes to unified logging. The key and raw values are stored, so changing either
/// loses a saved choice.
package enum LogLevelSetting: String, Hashable, Sendable, CaseIterable {
    case error
    case warn
    case info
    case debug

    package static let key = "logLevel"

    static var current: LogLevelSetting { saved(in: .standard) }

    static func saved(in defaults: UserDefaults) -> LogLevelSetting {
        defaults.enumValue(forKey: key, default: .info)
    }

    package var label: String {
        switch self {
        case .error: "Error"
        case .warn: "Warning"
        case .info: "Info"
        case .debug: "Debug"
        }
    }

    func includes(_ line: LogLevelSetting) -> Bool {
        line.verbosity <= verbosity
    }

    private var verbosity: Int {
        switch self {
        case .error: 0
        case .warn: 1
        case .info: 2
        case .debug: 3
        }
    }
}
