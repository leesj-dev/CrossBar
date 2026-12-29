import CrossBarAccounts
import Foundation
import Observation

/// How the limits are shown, as chosen in Settings and by clicking a row.
@MainActor
@Observable
final class DisplaySettings {
    private static let meterStyleKey = "meterStyle"
    private static let resetDisplayModeKey = "resetDisplayMode"
    private static let menuBarHiddenAccountsKey = "menuBarHiddenAccounts"
    private static let menuBarMergesKey = "menuBarMergesSameKind"
    private static let priorityWarningKey = "priorityWarning"
    private static let priorityCriticalKey = "priorityCritical"
    private static let paceMarksKey = "paceMarks"

    private let defaults: UserDefaults

    var meterStyle: MeterStyle {
        didSet { defaults.set(meterStyle.rawValue, forKey: Self.meterStyleKey) }
    }

    var resetDisplayMode: ResetDisplayMode {
        didSet { defaults.set(resetDisplayMode.rawValue, forKey: Self.resetDisplayModeKey) }
    }

    /// Accounts unchecked under Menu Bar Icons. Saved as the ones left out, so an account added later shows.
    private(set) var menuBarHiddenAccountIDs: Set<String> {
        didSet { defaults.set(Array(menuBarHiddenAccountIDs).sorted(), forKey: Self.menuBarHiddenAccountsKey) }
    }

    /// Checked accounts of one kind share a single menu bar mark, their limits side by side.
    var menuBarMergesSameKind: Bool {
        didSet { defaults.set(menuBarMergesSameKind, forKey: Self.menuBarMergesKey) }
    }

    var priorityLimits: PriorityLimits {
        didSet {
            defaults.set(priorityLimits.warning, forKey: Self.priorityWarningKey)
            defaults.set(priorityLimits.critical, forKey: Self.priorityCriticalKey)
        }
    }

    /// Usage bars mark where usage would be at an even pace through the window.
    var showsPaceMarks: Bool {
        didSet { defaults.set(showsPaceMarks, forKey: Self.paceMarksKey) }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        meterStyle = defaults.enumValue(forKey: Self.meterStyleKey, default: .remaining)
        resetDisplayMode = defaults.enumValue(forKey: Self.resetDisplayModeKey, default: .relative)
        menuBarHiddenAccountIDs = Set(defaults.stringArray(forKey: Self.menuBarHiddenAccountsKey) ?? [])
        menuBarMergesSameKind = defaults.bool(forKey: Self.menuBarMergesKey, default: false)
        priorityLimits = PriorityLimits(
            warning: defaults.object(forKey: Self.priorityWarningKey) as? Int ?? PriorityLimits.standard.warning,
            critical: defaults.object(forKey: Self.priorityCriticalKey) as? Int ?? PriorityLimits.standard.critical
        )
        showsPaceMarks = defaults.bool(forKey: Self.paceMarksKey, default: false)
    }

    func showsInMenuBar(_ cardID: String) -> Bool {
        !menuBarHiddenAccountIDs.contains(cardID)
    }

    func setShowsInMenuBar(_ shows: Bool, cardID: String) {
        if shows { menuBarHiddenAccountIDs.remove(cardID) } else { menuBarHiddenAccountIDs.insert(cardID) }
    }
}
