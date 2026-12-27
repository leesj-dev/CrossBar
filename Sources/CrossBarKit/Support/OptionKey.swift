import AppKit
import Observation

/// Whether Option is down, for a menu that shows more while it is. SwiftUI builds a menu's items before the menu
/// opens, so they have to follow the key and can't ask for it then.
@MainActor
@Observable
final class OptionKey {
    static let shared = OptionKey(followsKeyboard: true)

    private(set) var isDown = false

    init(followsKeyboard: Bool = false) {
        guard followsKeyboard else { return }
        // Both stay for as long as the app runs.
        _ = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let flags = event.modifierFlags
            MainActor.assumeIsolated { self?.update(flags) }
            return event
        }
        // An open menu keeps the key's events to itself.
        _ = NotificationCenter.default.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
    }

    /// Without an event, for a key that went down or up while another app had the keyboard.
    func update(_ flags: NSEvent.ModifierFlags = NSEvent.modifierFlags) {
        let isDown = flags.contains(.option)
        if isDown != self.isDown { self.isDown = isDown }
    }
}
