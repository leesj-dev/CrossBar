import CrossBarUsage
import Observation
import SwiftUI

enum PopoverScreen: Hashable, Sendable {
    case dashboard
    case settings

    var slideRank: Int {
        switch self {
        case .dashboard: 0
        case .settings: 1
        }
    }
}

enum SettingsTab: Hashable, Sendable, CaseIterable {
    case general, display, alerts, devices, advanced

    var title: String {
        switch self {
        case .general: "General"
        case .display: "Display"
        case .alerts: "Alerts"
        case .devices: "Devices"
        case .advanced: "Advanced"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .display: "macwindow"
        case .alerts: "bell"
        case .devices: "iphone"
        case .advanced: "terminal"
        }
    }
}

enum AccountSheet: Hashable, Identifiable, Sendable {
    case add
    /// Signs the account of this card in again, in place of adding a new one.
    case signInAgain(cardID: String)

    var id: Self { self }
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
            leaveAccountPage()
        }
    }
    private(set) var screenSlideFrom = PopoverScreen.dashboard
    private(set) var screenSlideID = 0
    /// The account whose page the Accounts tab shows in place of its list.
    var accountPageID: String?
    var accountSheet: AccountSheet?
    var dashboardTab = DashboardTab.usage {
        didSet {
            guard dashboardTab != oldValue else { return }
            if dashboardTab == .accounts { tabBeforeAccounts = oldValue }
            if oldValue == .accounts { leaveAccountPage() }
        }
    }
    /// Where Return goes back to from the Accounts tab.
    private var tabBeforeAccounts = DashboardTab.usage
    /// The account page on screen: the top bar shows its name in place of the tabs.
    var openAccountPage: String? { screen == .dashboard && dashboardTab == .accounts ? accountPageID : nil }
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
        if openAccountPage != nil {
            withAnimation(Motion.navigation) { accountPageID = nil }
            return true
        }
        guard screen != .dashboard else { return false }
        withAnimation(Motion.modeSwitch) { screen = .dashboard }
        return true
    }

    func toggle(_ target: PopoverScreen) {
        withAnimation(Motion.modeSwitch) { screen = screen == target ? .dashboard : target }
    }

    func openAccounts(_ cardID: String?) {
        dashboardTab = .accounts
        withAnimation(Motion.modeSwitch) { screen = .dashboard }
        accountPageID = cardID
    }

    /// Return: opens the Accounts tab from anywhere. There it steps back from an account's page, then to the
    /// tab that was open before.
    func toggleAccounts() {
        if screen != .dashboard || dashboardTab != .accounts {
            openAccounts(nil)
        } else if !back() {
            dashboardTab = tabBeforeAccounts
        }
    }

    func showDashboard(on tab: DashboardTab) {
        leaveAccountPage()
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
        // The sheet of an empty Usage tab outlives the panel; the Accounts tab's never did.
        if dashboardTab == .accounts { leaveAccountPage() }
        settingsTab = .general
        modelsFocusDay = nil
    }

    /// The page and the sheet belong to the Accounts tab, so neither may be there still when it is opened again.
    private func leaveAccountPage() {
        accountPageID = nil
        accountSheet = nil
    }
}
