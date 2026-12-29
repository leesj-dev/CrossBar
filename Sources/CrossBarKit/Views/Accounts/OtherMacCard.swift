import CrossBarAccounts
import CrossBarLink
import CrossBarSeats
import SwiftUI

/// Another Mac and its apps. Their accounts can be changed from here while that Mac is online, and nobody can sign
/// in to them from here.
struct OtherMacCard: View {
    let mac: LinkMac

    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @Environment(LimitsStore.self) private var limitsStore
    @Environment(PopoverState.self) private var popover
    @Environment(\.concealsAccountNames) private var concealsAccountNames

    private var link: LinkStore { container.link }

    private var content: SeatRows {
        SeatRows(
            states: mac.apps.filter { $0.presence != .unused }, cards: layout.orderedCards(), keys: container.accountKeys.keys,
            addresses: mac.names,
            limits: LimitSummary.reader(layout, limitsStore),
            isElsewhere: true, concealsNames: concealsAccountNames)
    }

    /// The first app that has to be confirmed. The words come from that Mac.
    private var asking: (seat: OtherMacSeat, change: OtherMacChange, question: OtherMacChange.Question)? {
        for state in mac.apps {
            let seat = OtherMacSeat(mac: mac.id, app: state.app)
            if let change = link.changesElsewhere[seat], let question = change.question {
                return (seat, change, Self.confirmation(question, app: state.app, account: change.account, macName: mac.name, rows: content))
            }
        }
        return nil
    }

    var body: some View {
        let content = content
        let rows = content.rows
        let asking = asking
        VStack(alignment: .leading, spacing: DashboardGrid.headerGap) {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                MacCardHeader(name: mac.name, note: Self.note(mac, now: context.date), isHub: link.hubID == mac.id)
            }
            VStack(spacing: 0) {
                if rows.isEmpty {
                    Text(mac.apps.isEmpty ? "This Mac hasn’t reported its apps yet." : "No apps in use.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, DashboardGrid.cardPadding)
                        .padding(.vertical, PanelMetrics.controlRowPadding)
                }
                ForEach(rows) { row in
                    OtherMacRow(row: row, mac: mac, content: content, change: link.changesElsewhere[OtherMacSeat(mac: mac.id, app: row.app)])
                }
            }
            .cardSurface()
        }
        .confirmationDialog(
            asking?.question.title ?? "",
            isPresented: Binding(get: { asking != nil }, set: { isShown in
                // Agreeing has put another change in its place by now.
                if !isShown, let asking, link.changesElsewhere[asking.seat]?.id == asking.change.id { link.dismissChange(asking.seat) }
            }),
            titleVisibility: .visible, presenting: asking
        ) { asking in
            Button(asking.question.confirm) {
                link.change(asking.seat, to: asking.change.account, confirmedSessions: asking.question.sessions)
            }
        } message: { asking in
            Text(asking.question.message)
        }
        .onChange(of: popover.popoverShown) { _, shown in
            if !shown, let asking = self.asking { link.dismissChange(asking.seat) }
        }
    }

    static func confirmation(_ question: OtherMacChange.Question, app: SeatApp, account: AccountKey,
                             macName: String, rows: SeatRows) -> OtherMacChange.Question {
        let local = SeatChangeQuestion(app: app, account: account, isSignIn: false, sessions: question.sessions)
        return .init(title: rows.concealsNames ? local.title(rows.title(for: account)) : question.title,
                     message: "On \(rows.concealsNames ? "your other Mac" : macName): \(question.message)",
                     confirm: question.confirm, sessions: question.sessions)
    }

    static func note(_ mac: LinkMac, now: Date) -> String? {
        guard !mac.isOnline else { return nil }
        return mac.lastSeenAt.map { "Last seen \(Formatters.ago($0, now: now))" } ?? "Offline"
    }
}

private struct OtherMacRow: View {
    let row: SeatRow
    let mac: LinkMac
    let content: SeatRows
    let change: OtherMacChange?

    @Environment(AppContainer.self) private var container

    private var seat: OtherMacSeat { OtherMacSeat(mac: mac.id, app: row.app) }

    /// The account the app is going to, whoever asked for it.
    private var target: AccountKey? {
        if let change, change.isOpen { return change.account }
        return mac.isOnline && mac.busy?.app == row.app ? mac.busy?.account : nil
    }

    var body: some View {
        let failure = change?.failure.map(content.shown)
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            SeatAppLine(
                row: row, target: target.map(content.title(for:)), hasMenu: mac.isOnline && row.hasMenu,
                isMenuDisabled: mac.busy != nil, labelSuffix: " on \(mac.name)"
            ) { choice in
                if choice.action == .change { container.link.change(seat, to: choice.key) }
            }
            // As it was when that Mac was last seen.
            .opacity(mac.isOnline ? 1 : 0.5)
            if mac.isOnline, let problem = row.problem { SeatNotice(app: row.app, text: problem) }
            if let failure, failure != row.problem {
                SeatNotice(app: row.app, text: failure) { container.link.dismissChange(seat) }
            }
        }
        .padding(.bottom, failure != nil || (mac.isOnline && row.problem != nil) ? Theme.Spacing.xs : 0)
        .padding(.horizontal, DashboardGrid.cardPadding)
        .padding(.vertical, PanelMetrics.controlRowPadding)
    }
}
