import AppKit

/// Explicit appearance override for the whole app; `.system` follows macOS. Applied as
/// `NSApp.appearance` — the panel hosting ignores SwiftUI's `preferredColorScheme`, so the override
/// has to happen at the AppKit level, and the menu-bar panel inherits it. The menu-bar label is
/// unaffected (template image).
enum AppearanceSetting: String, Hashable, Sendable, CaseIterable {
    case system
    case light
    case dark

    static let key = "appearance"

    static var current: AppearanceSetting { UserDefaults.standard.enumValue(forKey: key, default: .system) }

    var label: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }

    @MainActor
    static func applyCurrent() {
        NSApplication.shared.appearance = current.nsAppearance
    }
}
