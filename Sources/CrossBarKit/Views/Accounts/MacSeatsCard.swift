import AppKit
import CrossBarSeats
import SwiftUI
import SystemConfiguration

extension EnvironmentValues {
    /// The computer's name as System Settings has it.
    @Entry var macName = MacName.current
}

private enum MacName {
    static let current = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
}

/// This Mac and its apps, each with the account it is signed in to.
struct MacSeatsCard: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @Environment(WidgetDataStore.self) private var dataStore
    @Environment(PopoverState.self) private var popover
    @Environment(\.macName) private var macName
    @Environment(\.concealsAccountNames) private var concealsAccountNames
    @AppStorage("crossbar.accounts.showsUnusedApps") private var showsUnusedApps = false
    @State private var flow: SeatChangeFlow

    init(flow: SeatChangeFlow = SeatChangeFlow()) {
        _flow = State(initialValue: flow)
    }

    private var seats: SeatStore { container.seats }

    private var content: SeatRows {
        SeatRows(
            states: seats.states, plans: seats.plans, providers: layout.orderedProviders(), keys: container.accountKeys.keys,
            limits: { LimitSummary.text(for: $0, descriptors: layout.registry.descriptors(for:), data: dataStore.data(for:)) },
            concealsNames: concealsAccountNames)
    }

    var body: some View {
        let content = content
        let rows = content.rows
        let unused = Set(rows.map(\.app).filter(isHidden))
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: DashboardGrid.headerGap) {
                header
                VStack(spacing: 0) {
                    ForEach(rows.filter { showsUnusedApps || !unused.contains($0.app) }) { row in
                        SeatRowView(row: row, content: content) { choice in
                            Task { await flow.choose(choice, for: row.app, in: seats) }
                        }
                    }
                    if !unused.isEmpty { unusedAppsButton }
                }
                .cardSurface()
            }
            .confirmationDialog(
                flow.question.map { $0.title(content.title(for: $0.account)) } ?? "",
                isPresented: Binding(get: { flow.question != nil }, set: { if !$0 { flow.question = nil } }),
                titleVisibility: .visible,
                presenting: flow.question
            ) { question in
                Button(SeatChangeFlow.Question.confirm) { Task { await flow.confirm(question, in: seats) } }
            } message: { question in
                Text(question.message)
            }
            .onChange(of: popover.popoverShown) { _, shown in
                if !shown { flow.question = nil }
            }
        }
    }

    /// An app nobody uses stays out of the way unless something is going on with it.
    private func isHidden(_ app: SeatApp) -> Bool {
        seats.state(of: app)?.presence == .unused && seats.busy != app
            && seats.failures[app] == nil && seats.pendingSignIns[app] == nil
    }

    private var header: some View {
        HStack(spacing: 0) {
            Text(macName)
                .font(DashboardGrid.headerFont)
                .lineLimit(1)
                // Many Macs are named after their owner.
                .blur(radius: concealsAccountNames ? 4 : 0)
            Spacer(minLength: DashboardGrid.columnGap)
            Image(systemName: "laptopcomputer")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, DashboardGrid.cardPadding)
        .frame(height: DashboardGrid.headerHeight)
    }

    private var unusedAppsButton: some View {
        Button {
            withAnimation(Motion.spring) { showsUnusedApps.toggle() }
        } label: {
            Text(showsUnusedApps ? "Hide unused apps" : "Show unused apps")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, DashboardGrid.cardPadding)
                .padding(.vertical, PanelMetrics.controlRowPadding)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// An app, the account it uses, and what the user has to know or do about it.
private struct SeatRowView: View {
    let row: SeatRow
    let content: SeatRows
    let choose: (SeatChoice) -> Void

    @Environment(AppContainer.self) private var container

    /// The notes under an app line up with its name.
    static let iconSide: CGFloat = 18
    static let iconGap = Theme.Spacing.m

    private var seats: SeatStore { container.seats }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(spacing: Self.iconGap) {
                ProviderIcon(id: row.app.provider, side: Self.iconSide)
                    .accessibilityHidden(true)
                Text(row.app.displayName)
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: Theme.Spacing.m)
                account
            }
            .frame(minHeight: 22)
            if let problem = row.problem {
                SeatNotice(text: problem)
            }
            // A change that could not be undone is the app's problem as well.
            if let failure = seats.failures[row.app].map(content.shown), failure != row.problem {
                SeatNotice(text: failure) { seats.dismissFailure(of: row.app) }
            }
            if let pending = seats.pendingSignIns[row.app] {
                SignInNote(app: row.app, account: content.title(for: pending.account), step: pending.step) {
                    seats.dismissSignIn(to: row.app)
                }
                .padding(.leading, Self.iconSide + Self.iconGap)
            }
        }
        .padding(.horizontal, DashboardGrid.cardPadding)
        .padding(.vertical, PanelMetrics.controlRowPadding)
        .onHover { inside in
            // The menu is about to open, so what it says about running sessions should be true now.
            if inside, row.hasMenu, !seats.isBusy { Task { await seats.refreshPlans() } }
        }
    }

    @ViewBuilder
    private var account: some View {
        if seats.busy == row.app, let target = seats.busyAccount {
            HStack(spacing: Theme.Spacing.s) {
                MotionAwareProgressView(controlSize: .mini)
                Text(content.title(for: target))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .accessibilityElement()
            .accessibilityLabel("Changing \(row.app.displayName) to \(content.title(for: target))")
        } else if row.hasMenu {
            Menu {
                SeatMenuItems(row: row, choose: choose)
            } label: {
                HStack(spacing: Theme.Spacing.xs) {
                    SeatAccountName(row: row)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            // One change runs at a time.
            .disabled(seats.isBusy)
            .accessibilityLabel("\(row.app.displayName) Account")
            .accessibilityValue(row.currentText)
        } else {
            SeatAccountName(row: row)
        }
    }
}

private struct SeatAccountName: View {
    let row: SeatRow

    var body: some View {
        if let name = row.current.first, row.current.count == 1, let provider = name.provider {
            text(isEmail: provider.isNamedByEmail).concealingAccountName(of: provider)
        } else {
            text(isEmail: false)
        }
    }

    private func text(isEmail: Bool) -> some View {
        Text(row.currentText)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(isEmail ? .middle : .tail)
    }
}

extension SeatRow {
    var currentText: String {
        guard current.isEmpty else { return current.map(\.text).joined(separator: ", ") }
        return problem == nil ? "Not signed in" : "Unknown"
    }
}

/// The accounts an app can use, each with what is left of its limits and what choosing it does.
struct SeatMenuItems: View {
    let row: SeatRow
    let choose: (SeatChoice) -> Void

    @Environment(PopoverState.self) private var popover: PopoverState?

    var body: some View {
        if let refusal = row.refusal {
            ForEach(refusal.wrapped(at: 56), id: \.self) { Text($0) }
            Divider()
        }
        ForEach(row.choices.filter { $0.action != .signIn }, content: item)
        let toSignIn = row.choices.filter { $0.action == .signIn }
        if !toSignIn.isEmpty {
            if toSignIn.count < row.choices.count { Divider() }
            ForEach(toSignIn, content: item)
        }
        let again = row.signInAgain
        if !again.isEmpty || row.offersAdding { Divider() }
        if !again.isEmpty {
            Menu("Sign In Again") {
                ForEach(again) { choice in Button(choice.title) { choose(choice) } }
            }
        }
        if row.offersAdding {
            Button("Add New Account…") { popover?.isAddingAccount = true }
        }
    }

    private func item(_ choice: SeatChoice) -> some View {
        // A toggle draws the system's checkmark beside a two-line item.
        Toggle(isOn: Binding(get: { choice.action == .none }, set: { _ in choose(choice) })) {
            Text(choice.title)
            Text(choice.detail)
        }
        .disabled(choice.isRefused)
    }
}

/// Why an app can't be read or changed, under its row.
private struct SeatNotice: View {
    let text: String
    var dismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: SeatRowView.iconGap) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.notice)
                .frame(width: SeatRowView.iconSide)
                .accessibilityHidden(true)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let dismiss { DismissButton(action: dismiss) }
        }
        .font(.system(size: 11))
    }
}

/// How a sign-in goes on: in the app that has just opened, or with a command in Terminal.
private struct SignInNote: View {
    let app: SeatApp
    let account: String
    let step: SignInStep
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.s) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.s) {
                Text(message)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                DismissButton(action: dismiss)
            }
            if case .runCommand(_, let command) = step {
                HStack(spacing: Theme.Spacing.m) {
                    Text(command)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                    }
                    .buttonStyle(.link)
                }
                .padding(.horizontal, Theme.Spacing.m)
                .padding(.vertical, 5)
                .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
        .font(.system(size: 11))
    }

    private var message: String {
        switch step {
        case .appOpened: "\(app.displayName) is open. Sign in to \(account) there."
        case .runCommand(let instruction, _): "To use \(account): \(instruction)"
        }
    }
}

private struct DismissButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 14, height: 14)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Dismiss")
    }
}
