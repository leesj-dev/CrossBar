import CrossBarUsage
import Observation
import SwiftUI

enum PopoverScreen: Hashable, Sendable {
    case dashboard
    case accounts
    case settings

    var slideRank: Int {
        switch self {
        case .dashboard: 0
        case .accounts: 1
        case .settings: 2
        }
    }
}

enum SettingsTab: Hashable, Sendable, CaseIterable {
    case general, display, alerts, advanced

    var title: String {
        switch self {
        case .general: "General"
        case .display: "Display"
        case .alerts: "Alerts"
        case .advanced: "Advanced"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .display: "macwindow"
        case .alerts: "bell"
        case .advanced: "terminal"
        }
    }
}

@MainActor
@Observable
final class PopoverState {
    var screen = PopoverScreen.dashboard {
        didSet {
            guard screen != oldValue else { return }
            // Recorded synchronously with the change — not via SwiftUI's `onChange`, which fires a
            // frame later and would let the popover paint the destination before the slide begins.
            // DashboardView reads these on its very next render to slide in from the screen being left.
            screenSlideFrom = oldValue
            screenSlideID += 1
            if screen != .accounts {
                customizeProviderID = nil
                isAddingAccount = false
            }
        }
    }
    private(set) var screenSlideFrom = PopoverScreen.dashboard
    private(set) var screenSlideID = 0
    var customizeProviderID: String?
    var isAddingAccount = false
    /// The account the Add Account sheet signs in again, in place of adding a new one.
    var signingInAgainProviderID: String?
    var dashboardTab = DashboardTab.usage
    /// False while `show(dashboardTab:)` snaps the segment thumb on panel reopen so it doesn't visibly slide from the old tab.
    var animatesTabChange = true
    var settingsTab = SettingsTab.general
    /// The day the Models tab shows by hour; nil for its daily chart. Lives here so Esc steps back to the
    /// daily chart before it closes the popover.
    var modelsFocusDay: CrossBarUsage.UsageDay?
    /// Whether the popover is on-screen. `StatusItemController` flips it at its show/hide chokepoints,
    /// synchronously with `makeKeyAndOrderFront`/`orderOut`, and `DashboardView` re-seeds the panel
    /// height on reopen from it. Deliberately not derived from occlusion or window key state: a
    /// `.canJoinAllSpaces` panel is briefly fully occluded mid Space-switch while still following the
    /// user on-screen. Never persisted.
    var popoverShown = false


    @discardableResult
    func back() -> Bool {
        if screen == .dashboard, dashboardTab == .models, modelsFocusDay != nil {
            withAnimation(Motion.navigation) { modelsFocusDay = nil }
            return true
        }
        if customizeProviderID != nil {
            withAnimation(Motion.navigation) { customizeProviderID = nil }
            return true
        }
        guard screen != .dashboard else { return false }
        withAnimation(Motion.modeSwitch) { screen = .dashboard }
        return true
    }

    func toggle(_ target: PopoverScreen) {
        withAnimation(Motion.modeSwitch) { screen = screen == target ? .dashboard : target }
    }

    func openAccounts(_ providerID: String?) {
        withAnimation(Motion.modeSwitch) {
            customizeProviderID = providerID
            screen = .accounts
        }
    }

    func showDashboard(on tab: DashboardTab) {
        dashboardTab = tab
        withAnimation(Motion.modeSwitch) { screen = .dashboard }
    }

    func show(dashboardTab: DashboardTab) {
        animatesTabChange = false
        self.dashboardTab = dashboardTab
        popoverShown = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            self?.animatesTabChange = true
        }
    }

    func reset() {
        if screen != .dashboard { screen = .dashboard }
        settingsTab = .general
        modelsFocusDay = nil
    }
}
