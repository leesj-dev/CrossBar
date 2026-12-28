import CrossBarSeats
import SwiftUI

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
            addresses: seats.addresses,
            limits: { LimitSummary.text(for: $0, descriptors: layout.registry.descriptors(for:), data: dataStore.data(for:)) },
            concealsNames: concealsAccountNames)
    }

    var body: some View {
        let content = content
        let rows = content.rows
        let unused = Set(rows.map(\.app).filter(isHidden))
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: DashboardGrid.headerGap) {
                MacCardHeader(name: container.link.chosenName?.name ?? macName, isHub: container.link.hubID.map { $0 == container.link.ownID } ?? false)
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
                Button(question.confirm) { Task { await flow.confirm(question, in: seats) } }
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

/// A Mac's name above its apps.
struct MacCardHeader: View {
    let name: String
    /// Such as when it was last seen.
    var note: String?
    var isHub = false

    @Environment(\.concealsAccountNames) private var concealsAccountNames

    var body: some View {
        HStack(spacing: 0) {
            Text(name)
                .font(DashboardGrid.headerFont)
                .lineLimit(1)
                // Many Macs are named after their owner.
                .blur(radius: concealsAccountNames ? 4 : 0)
            if isHub {
                Text("Hub")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize()
                    .padding(.leading, Theme.Spacing.s)
            }
            Spacer(minLength: DashboardGrid.columnGap)
            if let note {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            } else {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, DashboardGrid.cardPadding)
        .frame(height: DashboardGrid.headerHeight)
    }
}

/// An app, the account it uses, and what the user has to know or do about it.
struct SeatRowView: View {
    let row: SeatRow
    let content: SeatRows
    let choose: (SeatChoice) -> Void

    @Environment(AppContainer.self) private var container

    /// The notes under an app line up with its name.
    static let iconSide: CGFloat = 18
    static let iconGap = Theme.Spacing.m

    private var seats: SeatStore { container.seats }

    private var hasNote: Bool { row.problem != nil || seats.failures[row.app] != nil || seats.pendingSignIns[row.app] != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            HStack(spacing: Self.iconGap) {
                ProviderIcon(id: row.app.provider, side: Self.iconSide)
                    .accessibilityHidden(true)
                Text(row.app.displayName)
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 0)
                account
            }
            .frame(minHeight: 22)
            if let problem = row.problem {
                SeatNotice(app: row.app, text: problem)
            }
            // A change that could not be undone is the app's problem as well.
            if let failure = seats.failures[row.app].map(content.shown), failure != row.problem {
                SeatNotice(app: row.app, text: failure) { seats.dismissFailure(of: row.app) }
            }
            if let pending = seats.pendingSignIns[row.app] {
                SignInNote(app: row.app, account: content.shortTitle(for: pending.account)) {
                    Task { await seats.cancelSignIn(to: row.app) }
                }
                // Putting an app's previous account back is a change, and one runs at a time.
                .disabled(seats.isBusy && !row.app.signsInWithBrowser)
            }
        }
        // A line of text reaches lower than an app's row does, so the next row would look closer.
        .padding(.bottom, hasNote ? Theme.Spacing.xs : 0)
        .padding(.horizontal, DashboardGrid.cardPadding)
        .padding(.vertical, PanelMetrics.controlRowPadding)
        .onHover { inside in
            // The menu is about to open, so what it turns off because of running sessions should be true now.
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
                    AccountRowChevron(symbol: "chevron.down", size: 9)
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

struct SeatAccountName: View {
    let row: SeatRow

    var body: some View {
        Text(row.currentText)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(row.currentText.contains("@") ? .middle : .tail)
            .concealingAccountName(row.current.contains(where: \.isPrivate))
    }
}

extension SeatRow {
    var currentText: String {
        guard current.isEmpty else { return current.map(\.text).joined(separator: ", ") }
        return problem == nil ? "Not signed in" : "Unknown"
    }
}

extension SeatChoice {
    /// A menu item is named after what it does. Only the account's name is enough when choosing it uses it.
    fileprivate var menuTitle: String { action == .signIn ? "Sign In to \(title)…" : title }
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
        if row.offersAdding {
            Divider()
            Button("Add New Account…") { popover?.isAddingAccount = true }
        }
    }

    private func item(_ choice: SeatChoice) -> some View {
        // A toggle draws the system's checkmark beside a two-line item.
        Toggle(isOn: Binding(get: { choice.action == .none }, set: { _ in choose(choice) })) {
            Text(choice.menuTitle)
            if !choice.detail.isEmpty { Text(choice.detail) }
        }
        .disabled(choice.isRefused)
    }
}

/// How far around its label a small button takes a click. The button's own padding takes the space back, so
/// nothing moves.
private let hitMargin: CGFloat = 5

extension View {
    fileprivate func easierToHit() -> some View { padding(hitMargin).contentShape(Rectangle()) }
}

/// A line under an app's row, with its text below the app's name and its mark below the app's icon.
private struct SeatNote<Mark: View, Action: View>: View {
    let text: String
    var spokenText: String?
    var style = HierarchicalShapeStyle.primary
    @ViewBuilder let mark: Mark
    @ViewBuilder let action: Action

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: SeatRowView.iconGap) {
            mark
                .frame(width: SeatRowView.iconSide)
                .accessibilityHidden(true)
            Text(text)
                .accessibilityLabel(spokenText ?? text)
                .foregroundStyle(style)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            action
        }
        .font(.system(size: 11))
    }
}

/// Why an app can't be read or changed.
struct SeatNotice: View {
    let app: SeatApp
    let text: String
    var dismiss: (() -> Void)?

    var body: some View {
        // VoiceOver doesn't read the mark.
        SeatNote(text: text, spokenText: "Warning: \(text)") {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.notice)
        } action: {
            if let dismiss { DismissButton(action: dismiss).accessibilityLabel("Dismiss \(app.displayName) Notice") }
        }
    }
}

/// Where the user has to sign in now.
private struct SignInNote: View {
    let app: SeatApp
    let account: String
    let cancel: () -> Void

    var body: some View {
        // No break in the last words, so none of them is left alone on a line.
        SeatNote(text: "Sign in to \(account) in\u{A0}\(app.signsInWithBrowser ? "your\u{A0}browser" : app.displayName).", style: .secondary) {
            MotionAwareProgressView(controlSize: .mini)
                // Centered on the first line's lowercase letters.
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
        } action: {
            Button(action: cancel) { Text("Cancel").easierToHit() }
                .buttonStyle(.link)
                .padding(-hitMargin)
                .accessibilityLabel("Cancel \(app.displayName) Sign-In")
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
                // Ends where the row above does.
                .frame(width: 14, height: 14, alignment: .trailing)
                .easierToHit()
        }
        .buttonStyle(.plain)
        .padding(-hitMargin)
    }
}
