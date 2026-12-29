import Foundation

package enum RefreshSetting {
    /// The Refresh Every setting, in minutes.
    package static let minutesKey = "refreshIntervalMinutes"
    package static let minuteChoices = [1, 2, 5, 10, 15, 30]
    package static let defaultMinutes = 5

    /// Opening the panel refreshes limits read longer ago than this.
    package static let panelOpenMaxAge: TimeInterval = 60

    /// Limits never read yet are left to the pass already running.
    package static func panelOpenNeedsRefresh(lastRefreshAt: Date?, now: Date) -> Bool {
        guard let lastRefreshAt else { return false }
        return now.timeIntervalSince(lastRefreshAt) > panelOpenMaxAge
    }

    /// The chosen minutes, or the default when nothing valid is saved.
    static func minutes(in defaults: UserDefaults = .standard) -> Int {
        let saved = defaults.integer(forKey: minutesKey)
        return minuteChoices.contains(saved) ? saved : defaultMinutes
    }

    package static func interval(in defaults: UserDefaults) -> TimeInterval {
        TimeInterval(minutes(in: defaults) * 60)
    }

    /// How often limits are read: the Refresh Every setting.
    static var interval: TimeInterval { interval(in: .standard) }

    /// Fixed, so a short Refresh Every doesn't retry a failing account more often.
    static let failureBackoffBase: TimeInterval = 5 * 60
    static let failureBackoffCap: TimeInterval = 60 * 60
    /// The waits before each retry of a refresh that found no network path, about a minute in all.
    /// The account isn't flagged until the last retry fails.
    package static let offlineRetryDelays: [TimeInterval] = [2, 4, 8, 16, 32]

    static let secondaryReadInterval: TimeInterval = 60 * 60
    static let forcedResetGrantsMinimumAge: TimeInterval = 15 * 60
}
