import SwiftUI

struct DashboardContentView: View {
    @Environment(LayoutStore.self) private var layout
    @Environment(PopoverState.self) private var popover
    @Environment(UsageHistoryStore.self) private var history: UsageHistoryStore?
    @AppStorage(CostSetting.visibleKey) private var showsCost = CostSetting.visibleByDefault
    let reorderSpaceName: String

    @Binding var reorderLift: ReorderLift?
    @Binding var scrollPosition: ScrollPosition

    /// Half the space on each side of the content: it and the bar beside it each hold this much.
    static let barGap: CGFloat = 7

    var body: some View {
        PopoverScrollView {
            VStack(alignment: .leading, spacing: 0) {
                dashboardContent
            }
            .padding(.horizontal, PanelMetrics.margin)
            .padding(.vertical, Self.barGap)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollPosition($scrollPosition)
        .onChange(of: popover.dashboardTab) { scrollPosition.scrollTo(edge: .top) }
        .onChange(of: popover.openAccountPage) { scrollPosition.scrollTo(edge: .top) }
    }

    /// The Models and Sessions tabs and the Cost card read only local history, so they show without any
    /// account; the account empty state stands in for the limit cards only.
    @ViewBuilder
    private var dashboardContent: some View {
        switch popover.dashboardTab {
        case .usage:
            VStack(alignment: .leading, spacing: DashboardGrid.sectionSpacing) {
                if showsCost, let history {
                    CostCard(history: history)
                }
                accountContent
            }
        case .models:
            ModelsTabView()
        case .sessions:
            SessionsTabView()
        case .accounts:
            AccountsTabView(reorderSpaceName: reorderSpaceName, reorderLift: $reorderLift)
        }
    }

    @ViewBuilder
    private var accountContent: some View {
        if layout.registry.cards.isEmpty {
            EmptyDashboardView { popover.accountSheet = .add }
        } else if !layout.registry.cards.contains(where: \.isEnabled) {
            Text("All accounts are disabled. Turn one back on in Accounts.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 22)
        } else if layout.displayGroups.isEmpty {
            Text("Every metric is hidden. Turn them back on in Accounts.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 22)
        } else {
            DashboardList(
                reorderSpaceName: reorderSpaceName,
                reorderLift: $reorderLift
            )
        }
    }
}
