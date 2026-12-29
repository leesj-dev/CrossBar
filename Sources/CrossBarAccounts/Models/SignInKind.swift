import CrossBarSeats
import Foundation

/// The two kinds of account `crossbar switch` knows, spelled as their card ids spell them.
package enum SignInKind: String, Sendable, CaseIterable {
    case claude
    case codex

    /// In the order they are changed: the quick Keychain write before the app that has to restart.
    package var apps: [SeatApp] {
        switch self {
        case .claude: [.claudeCode, .claudeApp]
        case .codex: [.codex]
        }
    }
}
