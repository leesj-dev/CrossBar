import AppKit
import KeyboardShortcuts
import SwiftUI

struct SettingsScreen: View {
    var openURL: (URL) -> Void = { _ = NSWorkspace.shared.open($0) }
    var notifications = AppNotifications.shared

    @Environment(AppContainer.self) private var container
    @Environment(PopoverState.self) private var popover
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(LayoutStore.self) private var layout
    @AppStorage(AppearanceSetting.key) private var appearance = AppearanceSetting.system
    @AppStorage(TimeFormatSetting.key) private var timeFormat = TimeFormatSetting.auto
    @AppStorage(DashboardTab.defaultKey) private var defaultTab = DashboardTab.DefaultSetting.usage
    @AppStorage(RefreshSetting.minutesKey) private var refreshMinutes = RefreshSetting.defaultMinutes
    @AppStorage(PaceMilestone.critical.settingKey) private var criticalAlert = false
    @AppStorage(PaceMilestone.warning.settingKey) private var warningAlert = false
    @AppStorage(PaceMilestone.closeToRunningOut.settingKey) private var closeToRunningOut = false
    @AppStorage(PaceMilestone.useItOrLoseIt.settingKey) private var useItOrLoseIt = false
    @AppStorage(LogLevelSetting.key) private var logLevel = LogLevelSetting.info
    @AppStorage(CostSetting.visibleKey) private var showsCost = true
    @State private var notificationsDenied = false
    @State private var scrollPosition = ScrollPosition(edge: .top)

    /// How far a grouped `Form` already sets its cards in from every edge.
    private static let formRowInset: CGFloat = 20
    private static let alertColumnWidth: CGFloat = 56

    var body: some View {
        Form {
            switch popover.settingsTab {
            case .general: generalTab
            case .display: displayTab
            case .alerts: alertsTab
            case .advanced: advancedTab
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.never)
        .contentMargins(.top, DashboardContentView.barGap - Self.formRowInset, for: .scrollContent)
        .contentMargins(.bottom, PanelMetrics.margin - Self.formRowInset, for: .scrollContent)
        .padding(.horizontal, PanelMetrics.margin - Self.formRowInset)
        .scrollPosition($scrollPosition)
        .onChange(of: popover.settingsTab) { scrollPosition.scrollTo(edge: .top) }
        .onChange(of: popover.screen, initial: true) { _, screen in
            if screen == .settings {
                scrollPosition.scrollTo(edge: .top)
                container.launchAtLogin.refreshStatusInBackground()
                container.commandLineTool.refreshStatusInBackground()
                if criticalAlert || warningAlert || closeToRunningOut || useItOrLoseIt { checkNotificationPermission() }
            }
        }
    }

    @ViewBuilder
    private var generalTab: some View {
        Section {
            Toggle("Show Cost card", isOn: $showsCost)
            Toggle("Launch at Login", isOn: Binding(
                get: { container.launchAtLogin.isEnabled },
                set: { container.launchAtLogin.update(to: $0) }
            ))
            picker("Default Tab", selection: $defaultTab, options: DashboardTab.DefaultSetting.allCases.map { ($0, $0.label) })
            picker("Refresh Every", selection: $refreshMinutes, options: RefreshSetting.minuteChoices.map { ($0, $0 == 1 ? "1 minute" : "\($0) minutes") })
                .onChange(of: refreshMinutes) { container.refreshIntervalChanged() }
            LabeledContent("Global Shortcut") {
                GlobalShortcutRecorder()
                    .disabled(popover.screen != .settings)
            }
        } footer: {
            if let errorMessage = container.launchAtLogin.errorMessage {
                SettingsNote(errorMessage)
            }
        }
        .onChange(of: defaultTab) { _, newValue in
            if let tab = newValue.fixedTab { popover.dashboardTab = tab }
        }
        Section("Appearance") {
            picker("Theme", selection: $appearance, options: AppearanceSetting.allCases.map { ($0, $0.label) })
                .onChange(of: appearance) { AppearanceSetting.applyCurrent() }
            picker("Time Format", selection: $timeFormat, options: TimeFormatSetting.allCases.map { ($0, $0.label) })
        }
    }

    @ViewBuilder
    private var displayTab: some View {
        @Bindable var dataStore = dataStore
        Section {
            ForEach(layout.orderedProviders()) { provider in
                Toggle(isOn: Binding(
                    get: { dataStore.showsInMenuBar(provider.id) },
                    set: { dataStore.setShowsInMenuBar($0, providerID: provider.id) }
                )) {
                    HStack(spacing: 8) {
                        ProviderIcon(id: provider.icon, side: 16, inset: 0.04)
                        Text(provider.accountName)
                    }
                }
                .toggleStyle(.checkbox)
            }
            Toggle(isOn: $dataStore.menuBarMergesSameKind) {
                titled("Merge Same Provider", info: "Accounts of one provider share a single icon, with their limits side by side")
            }
        } header: {
            titled("Menu Bar Icons", info: "Each checked account shows its Session and Weekly limits")
        }
        Section("Usage") {
            picker("Show Usage As", selection: $dataStore.meterStyle, options: WidgetDisplayMode.allCases.map { ($0, $0.label) })
            picker("Reset Times", selection: $dataStore.resetDisplayMode, options: ResetDisplayMode.allCases.map { ($0, $0.label) })
            Toggle(isOn: $dataStore.showsPaceMarks) {
                titled("Pace Marks", info: "Where usage would be at an even pace")
            }
        }
        Section {
            ForEach(ProviderKind.unifiable, id: \.self) { kind in
                Toggle(isOn: Binding(
                    get: { layout.unifiesAccounts(of: kind) },
                    set: { unifies in withAnimation(Motion.spring) { _ = layout.setUnifiesAccounts(unifies, of: kind) } }
                )) {
                    HStack(spacing: 8) {
                        ProviderIcon(id: kind.rawValue, side: 16, inset: 0.04)
                        Text(kind.displayName)
                    }
                }
            }
        } header: {
            titled("Unify Accounts", info: "Show usage limits as if all accounts were one")
        }
    }

    @ViewBuilder
    private var alertsTab: some View {
        @Bindable var dataStore = dataStore
        Section("Thresholds") {
            levelPicker("Warning", severity: .warning, selection: $dataStore.priorityLimits.warning, options: PriorityLimits.warningOptions)
            levelPicker("Critical", severity: .critical, selection: $dataStore.priorityLimits.critical, options: PriorityLimits.criticalOptions)
        }
        Section {
            alertRow("Warning", info: "When a limit runs low", notify: $warningAlert) {
                severityDot(.warning)
            }
            alertRow("Critical", info: "When a limit turns critically low", notify: $criticalAlert) {
                severityDot(.critical)
            }
            alertRow("Burning Fast", info: "Will run out before it resets", notify: $closeToRunningOut) {
                Image(systemName: "flame.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.severityColor(.warning))
            }
            alertRow("Use It or Lose It", info: "Over 50% left a day before its reset", notify: $useItOrLoseIt) {
                Image(systemName: "hourglass.tophalf.filled")
                    .font(.system(size: 9))
                    .foregroundStyle(Theme.severityColor(.normal))
            }
        } header: {
            HStack {
                Text("Alerts")
                Spacer()
                Text("Notify")
                    .fontWeight(.regular)
                    .foregroundStyle(.secondary)
                    .frame(width: Self.alertColumnWidth)
            }
        } footer: {
            if notificationsDenied {
                notificationSettingsButton
            }
        }
    }

    var notificationSettingsButton: some View {
        Button {
            openURL(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier!)")!)
            (NSApp.keyWindow as? MenuBarPanel)?.onDismiss?()
        } label: {
            Text("Notifications are off for CrossBar in \(Text("System Settings").foregroundColor(.accentColor)).")
                .font(.system(size: 11))
                .foregroundStyle(Theme.notice)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var advancedTab: some View {
        @Bindable var hideFromScreenShare = container.hideFromScreenShare
        if let updater = container.updater {
            Section {
                Toggle("Check for Updates Automatically", isOn: Binding(
                    get: { updater.automaticallyChecksForUpdates },
                    set: { updater.automaticallyChecksForUpdates = $0 }
                ))
                LabeledContent("Version \(AppInfo.version)") {
                    Button("Check Now") { updater.checkForUpdates() }
                        .disabled(!updater.canCheckForUpdates)
                }
            } header: {
                Text("Updates")
            }
        }
        Section {
            Toggle(isOn: $hideFromScreenShare.isEnabled) {
                titled("Privacy Mode", info: "Hide usage and account names from screenshots and recordings")
            }
        } header: {
            Text("Privacy")
        }
        Section {
            LabeledContent {
                switch container.commandLineTool.status {
                case .installed:
                    Button("Uninstall") { container.commandLineTool.uninstall() }
                case .notInstalled, .linkedToAnotherCopy:
                    Button("Install…") { container.commandLineTool.install() }
                case .conflict:
                    Text("Unavailable")
                        .foregroundStyle(.secondary)
                }
            } label: {
                titled("Terminal Helper", info: "Adds a global crossbar command that prints the usage the app last fetched.")
            }
        } header: {
            Text("Command Line")
        } footer: {
            if container.commandLineTool.status == .conflict {
                SettingsNote("\(container.commandLineTool.destinationPath) already exists and wasn't installed by CrossBar.")
            } else if let errorMessage = container.commandLineTool.errorMessage {
                SettingsNote(errorMessage)
            } else if case .linkedToAnotherCopy = container.commandLineTool.status {
                SettingsNote("\(container.commandLineTool.destinationPath) points at another copy of CrossBar. Install points it at this one.")
            }
        }
        Section {
            Picker(selection: $logLevel) {
                ForEach(LogLevelSetting.allCases, id: \.self) { Text($0.label).tag($0) }
            } label: {
                titled("Log Level", info: "How much detail CrossBar writes to the macOS log. Choose Debug while you reproduce a problem.")
            }
        } header: {
            Text("Debug")
        }
    }

    private func picker<Value: Hashable>(_ label: String, selection: Binding<Value>, options: [(Value, String)]) -> some View {
        Picker(label, selection: selection) {
            ForEach(options, id: \.0) { Text($0.1).tag($0.0) }
        }
    }

    private func levelPicker(_ title: String, severity: WidgetData.MeterSeverity, selection: Binding<Int>, options: [Int]) -> some View {
        Picker(selection: selection) {
            ForEach(options, id: \.self) { Text("\($0)% left").tag($0) }
        } label: {
            HStack(spacing: 8) {
                severityDot(severity)
                Text(title)
            }
        }
    }

    private func severityDot(_ severity: WidgetData.MeterSeverity) -> some View {
        Circle().fill(Theme.severityColor(severity)).frame(width: 8, height: 8)
    }

    /// One alert condition: its mark and title, a switch that lists it in the menu bar, and one that notifies about it.
    /// Warning and Critical always show in the menu bar, so a nil `priority` draws that switch on and dimmed.
    private func alertRow(
        _ title: String, info: String, notify: Binding<Bool>, @ViewBuilder mark: () -> some View
    ) -> some View {
        HStack {
            HStack(spacing: 8) {
                mark().frame(width: 8)
                titled(title, info: info)
            }
            Spacer()
            Toggle("Notify About \(title)", isOn: notify)
                .frame(width: Self.alertColumnWidth)
                .onChange(of: notify.wrappedValue) { _, enabled in
                    if enabled { checkNotificationPermission() }
                }
        }
        .toggleStyle(.switch)
        .labelsHidden()
    }

    /// A row's title followed by an info icon that shows what the row does on hover.
    private func titled(_ title: String, info: String) -> some View {
        HStack(spacing: 4) {
            Text(title)
            Image(systemName: "info.circle")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .hoverTooltip(info)
        }
    }

    private func checkNotificationPermission() {
        Task { notificationsDenied = await !notifications.requestAuthorization() }
    }
}

/// KeyboardShortcuts' recorder field has an `isolated deinit`. Built with Swift 6.2 for macOS before 26, that
/// deinit runs through the back-deployed runtime, which aborts the process ("pointer being freed was not
/// allocated"). The field is therefore made once and kept for the life of the app, so it is never deallocated.
private struct GlobalShortcutRecorder: NSViewRepresentable {
    @MainActor private static let recorder = KeyboardShortcuts.RecorderCocoa(for: .togglePopover)

    func makeNSView(context: Context) -> KeyboardShortcuts.RecorderCocoa {
        Self.recorder.removeFromSuperview()
        return Self.recorder
    }

    func updateNSView(_ recorder: KeyboardShortcuts.RecorderCocoa, context: Context) {
        recorder.isEnabled = context.environment.isEnabled
    }
}

private struct SettingsNote: View {
    let text: LocalizedStringKey

    init(_ text: String) {
        self.text = LocalizedStringKey(text)
    }

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(Theme.notice)
            .fixedSize(horizontal: false, vertical: true)
    }
}
