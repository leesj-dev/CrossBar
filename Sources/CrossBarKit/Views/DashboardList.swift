import AppKit
import CrossBarSeats
import SwiftUI

struct DashboardList: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @Environment(LimitsStore.self) private var limitsStore
    @Environment(AccountRenameStore.self) private var renaming
    @Environment(PopoverState.self) private var popover
    let reorderSpaceName: String
    @Binding var reorderLift: ReorderLift?

    @State private var frameStore = ReorderFrameStore()
    @State private var activeMetricID: String?
    @State private var activeAccountID: String?
    @State private var activeFamilyID: String?

    var body: some View {
        let families = liveFamilies()
        VStack(alignment: .leading, spacing: DashboardGrid.sectionSpacing) {
            ForEach(families) { family in
                section(family)
                    .contextMenu { DashboardMenu(sections: DashboardMenus.provider(family), perform: perform) }
                    .opacity(activeFamilyID == Self.familyFrameID(family.id) ? 0 : 1)
                    .reorderFrame(id: Self.familyFrameID(family.id), in: .named(reorderSpaceName))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onPreferenceChange(ReorderFramePreferenceKey.self) { frameStore.frames = $0 }
        .animation(Motion.spring, value: families.map(\.id))
    }

    private func liveFamilies() -> [DashboardFamily] {
        limitsStore.families(in: layout.displayGroups)
    }

    private func plans(for family: DashboardFamily) -> [String: String] {
        Dictionary(uniqueKeysWithValues: family.accounts.compactMap { account in
            limitsStore.plan(for: account.id).map { (account.id, $0) }
        })
    }

    private func status(for account: DashboardAccount) -> AccountStatus {
        AccountStatus(
            refreshing: limitsStore.refreshingCardIDs.contains(account.id),
            notice: limitsStore.notice(for: account.id),
            staleness: limitsStore.stalenessHint(for: account.id),
            onFix: { popover.openAccounts(account.id) }
        )
    }

    /// Read only: the Accounts tab changes them.
    private func apps(using account: DashboardAccount) -> [SeatAppMark] {
        guard SeatRows.namesApps(for: layout.registry.cards) else { return [] }
        return container.seats.apps(using: account.id)
    }

    private func section(_ family: DashboardFamily) -> some View {
        DashboardFamilySection(family: family) {
            DashboardFamilyHeader(family: family)
                .highPriorityGesture(familyDragGesture(for: family))
        } account: { account in
            accountSection(account, in: family)
        }
    }

    private func accountSection(_ account: DashboardAccount, in family: DashboardFamily) -> some View {
        let accountStatus = status(for: account)
        return VStack(alignment: .leading, spacing: 0) {
            DashboardAccountCaption(account: account, plan: limitsStore.plan(for: account.id),
                                    status: accountStatus, hasSiblingAccounts: family.accounts.count > 1,
                                    apps: apps(using: account))
                .highPriorityGesture(accountDragGesture(for: account, in: family))
            rows(of: account, status: accountStatus)
        }
        .contextMenu {
            DashboardMenu(
                sections: DashboardMenus.account(account, status: accountStatus.notice ?? accountStatus.staleness),
                perform: perform
            )
        }
        .id(account.id)
        .opacity(activeAccountID == account.id ? 0 : 1)
        .reorderFrame(id: account.id, in: .named(reorderSpaceName))
    }

    private func rows(of account: DashboardAccount, status: AccountStatus) -> some View {
        DashboardLineStack(account: account) { line in
            DashboardLiveRow(
                line: line,
                resetClaim: container.resetClaim(for: account.id),
                onToggleMeterStyle: { container.display.meterStyle.toggle() },
                onToggleResetDisplay: { container.display.resetDisplayMode.toggle() }
            )
            .opacity(activeMetricID == line.id ? 0 : 1)
            .highPriorityGesture(metricDragGesture(for: line, accountID: account.id))
            .contentShape(Rectangle())
            .contextMenu {
                DashboardMenu(
                    sections: [DashboardMenus.metric(line.id)]
                        + DashboardMenus.account(account, status: status.notice ?? status.staleness),
                    perform: perform
                )
            }
            .reorderFrame(id: line.id, in: .named(reorderSpaceName))
        }
    }

    private func perform(_ command: DashboardCommand) {
        switch command {
        case .refresh(let accountIDs):
            Task { await container.limits.refreshAccounts(accountIDs) }
        case .manageAccounts:
            popover.openAccounts(nil)
        case .open(let url):
            NSWorkspace.shared.open(url)
        case .rename(let accountID):
            renaming.begin(accountID)
        case .editAccount(let accountID):
            popover.openAccounts(accountID)
        case .hide(let metricID):
            layout.setMetric(metricID, shown: false)
        }
    }

    private func visibleLineIDs(for accountID: String) -> [String] {
        liveFamilies().flatMap(\.accounts).first { $0.id == accountID }?.lines.map(\.id) ?? []
    }

    private func metricDragGesture(for line: DashboardLine, accountID: String) -> some Gesture {
        reorderDragGesture(
            id: line.id,
            coordinateSpaceName: reorderSpaceName,
            frameStore: frameStore,
            active: $activeMetricID,
            lift: $reorderLift,
            makeLift: { value in
                let preview = DashboardMetricRow(model: line.data.dashboardRow())
                    .padding(.horizontal, DashboardGrid.cardPadding)
                    .liftedRowSurface()
                return ReorderLift.make(id: line.id, preview: AnyView(preview), value: value, frames: frameStore.frames)
            },
            orderedIDs: { visibleLineIDs(for: accountID) },
            reorder: { layout.reorderMetric(dragged: line.id, target: $0, in: accountID) }
        )
    }

    private static func familyFrameID(_ familyID: String) -> String { "family:\(familyID)" }

    private func accountDragGesture(for account: DashboardAccount, in family: DashboardFamily) -> some Gesture {
        reorderDragGesture(
            id: account.id,
            coordinateSpaceName: reorderSpaceName,
            frameStore: frameStore,
            active: $activeAccountID,
            lift: $reorderLift,
            makeLift: { value in
                let preview = DashboardAccountRows(account: account, plan: limitsStore.plan(for: account.id),
                                                   hasSiblingAccounts: family.accounts.count > 1, apps: apps(using: account))
                    .padding(DashboardGrid.cardPadding)
                    .liftedRowSurface()
                return ReorderLift.make(id: account.id, preview: AnyView(preview), value: value, frames: frameStore.frames)
            },
            orderedIDs: { liveFamilies().first { $0.id == family.id }?.accounts.map(\.id) ?? [] },
            reorder: { layout.reorderCard(dragged: account.id, target: $0) }
        )
    }

    private func familyDragGesture(for family: DashboardFamily) -> some Gesture {
        let frameID = Self.familyFrameID(family.id)
        return reorderDragGesture(
            id: frameID,
            coordinateSpaceName: reorderSpaceName,
            frameStore: frameStore,
            active: $activeFamilyID,
            lift: $reorderLift,
            makeLift: { value in
                let plans = plans(for: family)
                let preview = DashboardFamilySection(family: family) { account in
                    DashboardAccountRows(account: account, plan: plans[account.id],
                                         hasSiblingAccounts: family.accounts.count > 1, apps: apps(using: account))
                }
                return ReorderLift.make(id: frameID, preview: AnyView(preview), value: value, frames: frameStore.frames)
            },
            orderedIDs: { liveFamilies().map { Self.familyFrameID($0.id) } },
            reorder: { target in
                layout.reorderFamily(dragged: family.id, target: String(target.dropFirst("family:".count)))
            }
        )
    }
}
