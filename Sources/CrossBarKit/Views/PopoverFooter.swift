import AppKit
import SwiftUI

struct PopoverFooter: View {
    @Environment(AppContainer.self) private var container
    @Environment(PopoverState.self) private var popover
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(LayoutStore.self) private var layout
    @Environment(\.colorScheme) private var colorScheme
    let screen: PopoverScreen

    @ViewBuilder
    var body: some View {
        Group {
            if screen == .dashboard {
                HStack(alignment: .center, spacing: 8) {
                    footerIdentity
                    Spacer(minLength: 8)
                    optionsMenu
                }
                .padding(.horizontal, 4)
            } else if screen == .accounts, popover.customizeProviderID == nil {
                addAccountButton
            } else {
                EmptyView()
            }
        }
        .frame(minHeight: 26)
        .padding(.horizontal, PanelMetrics.margin)
        .padding(.top, DashboardContentView.barGap)
        .padding(.bottom, PanelMetrics.margin)
        .frame(maxWidth: .infinity)
    }

    private var addAccountButton: some View {
        Button { popover.isAddingAccount = true } label: {
            Text("Add New Account")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }

    /// The Options pull-down behind a round button. Accounts and Settings carry their key equivalents
    /// only as labels: while the menu is closed `PopoverKeyReader` handles (and consumes) them first, so
    /// they can't double-fire. ⌘Q is unowned elsewhere, so it rides its menu item directly.
    private var optionsMenu: some View {
        Menu {
            Button { popover.toggle(.accounts) } label: {
                Label("Accounts", systemImage: "person.crop.circle")
            }
            .keyboardShortcut(.return, modifiers: [])

            Button { popover.toggle(.settings) } label: {
                Label("Settings", systemImage: "gearshape")
            }
            .keyboardShortcut(",")

            Divider()

            Link(destination: URL(string: "https://github.com/leesj-dev/CrossBar/issues/new/choose")!) {
                Label("Report an Issue…", systemImage: "ladybug")
            }

            if let updater = container.updater {
                Button { updater.checkForUpdates() } label: {
                    Label("Check for Updates…", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(!updater.canCheckForUpdates)
            }
            Button { AboutPanel.present() } label: {
                Label("About CrossBar", systemImage: "info.circle")
            }
            Button(role: .destructive) { NSApplication.shared.terminate(nil) } label: {
                Label("Quit CrossBar", systemImage: "power")
            }
            .keyboardShortcut("q")
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 26, height: 26)
                .background(Theme.controlFill, in: Circle())
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Options")
    }

    /// The version over the refresh countdown, as 0.7 showed them.
    private var footerIdentity: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("CrossBar \(AppInfo.version)")
            if !layout.displayGroups.isEmpty { nextUpdateButton }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private var nextUpdateButton: some View {
        Button {
            refreshNow()
        } label: {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                HStack(spacing: 5) {
                    Text(updateStatusText(now: context.date))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                    if isUpdating {
                        MotionAwareProgressView(controlSize: .mini)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("r", modifiers: .command)
        .hoverTooltip("Refresh now (⌘R)")
        .disabled(isUpdating)
    }

    private var isUpdating: Bool {
        container.isRefreshingNow || !dataStore.refreshingProviderIDs.isEmpty
    }

    private func refreshNow() {
        guard !isUpdating else { return }
        Task { await container.refreshNow() }
    }

    private func updateStatusText(now: Date) -> String {
        if isUpdating { return "Updating…" }
        if !container.accounts.accounts.contains(where: { $0.kind.refreshesAutomatically }) {
            return "Refresh"
        }
        let base = dataStore.lastRefreshAt ?? now
        let remaining = max(0, base.addingTimeInterval(RefreshSetting.interval).timeIntervalSince(now))
        let totalSeconds = Int(remaining.rounded(.up))
        if totalSeconds >= 60 {
            let minutes = Int((Double(totalSeconds) / 60).rounded(.up))
            return "Next update in \(minutes)m"
        }
        return "Next update in \(totalSeconds)s"
    }
}
