import Foundation

enum DashboardTab: String, Hashable, Sendable, CaseIterable {
    /// The tab the panel opens to, or `lastOpened` to reopen on whichever tab was last shown.
    static let defaultKey = "defaultDashboardTab"
    static let lastOpenedKey = "lastOpenedDashboardTab"

    case usage
    case models
    case sessions
    case accounts

    enum DefaultSetting: String, Hashable, Sendable, CaseIterable {
        case lastOpened
        case usage
        case models
        case sessions
        case accounts

        var label: String {
            switch self {
            case .lastOpened: "Last Opened"
            case .usage: DashboardTab.usage.label
            case .models: DashboardTab.models.label
            case .sessions: DashboardTab.sessions.label
            case .accounts: DashboardTab.accounts.label
            }
        }

        var fixedTab: DashboardTab? {
            switch self {
            case .lastOpened: nil
            case .usage: .usage
            case .models: .models
            case .sessions: .sessions
            case .accounts: .accounts
            }
        }
    }

    /// The tab to open on: the configured fixed tab, or the last opened tab (falling back to `.usage`).
    static func preferred(in defaults: UserDefaults = .standard) -> Self {
        let setting = defaults.enumValue(forKey: defaultKey, default: DefaultSetting.usage)
        return setting.fixedTab ?? defaults.enumValue(forKey: lastOpenedKey, default: .usage)
    }

    static func recordLastOpened(_ tab: Self, in defaults: UserDefaults = .standard) {
        defaults.set(tab.rawValue, forKey: lastOpenedKey)
    }

    var label: String {
        switch self {
        case .usage: "Usage"
        case .models: "Models"
        case .sessions: "Sessions"
        case .accounts: "Accounts"
        }
    }
}
