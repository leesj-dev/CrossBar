import SwiftUI

struct DashboardContentView: View {
    @Environment(LayoutStore.self) private var layout
    @Environment(PopoverState.self) private var popover
    @Environment(UsageHistoryStore.self) private var history: UsageHistoryStore?
    @Environment(\.reduceAnimations) private var reduceAnimations
    @AppStorage(CostSetting.visibleKey) private var showsCost = true
    let reorderSpaceName: String

    @Binding var reorderLift: ReorderLift?
    @Binding var scrollPosition: ScrollPosition

    /// Tracks `popover.dashboardTab`, deferred by one runloop turn on interactive switches so the top
    /// `CapsuleSegments` thumb commits its GPU spring animation before the incoming tab mounts.
    @State private var renderedTab: DashboardTab?
    @State private var tabSwapTask: Task<Void, Never>?

    /// Half the space on each side of the content: it and the bar beside it each hold this much.
    static let barGap: CGFloat = 7

    private var activeTab: DashboardTab {
        renderedTab ?? popover.dashboardTab
    }

    var body: some View {
        PopoverScrollView {
            VStack(alignment: .leading, spacing: 0) {
                widgetContent
            }
            .padding(.horizontal, PanelMetrics.margin)
            .padding(.vertical, Self.barGap)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollPosition($scrollPosition)
        .onAppear {
            renderedTab = popover.dashboardTab
        }
        .onDisappear {
            tabSwapTask?.cancel()
            tabSwapTask = nil
        }
        .onChange(of: popover.dashboardTab) { _, newTab in
            tabSwapTask?.cancel()
            tabSwapTask = nil
            // Programmatic/opening switches or Reduced Motion swap synchronously; interactive tab
            // clicks wait one tick so CoreAnimation commits the thumb's slide before mounting the tab.
            guard popover.popoverShown, popover.animatesTabChange, !reduceAnimations else {
                renderedTab = newTab
                scrollPosition.scrollTo(edge: .top)
                return
            }
            tabSwapTask = Task { @MainActor in
                // Yield one frame so CoreAnimation commits the tab thumb's GPU slide before mounting the tab body.
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled else { return }
                renderedTab = newTab
                scrollPosition.scrollTo(edge: .top)
            }
        }
    }

    /// The Models and Sessions tabs and the Cost card read only local history, so they show without any
    /// account; the account empty state stands in for the limit cards only.
    @ViewBuilder
    private var widgetContent: some View {
        switch activeTab {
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
        }
    }

    @ViewBuilder
    private var accountContent: some View {
        if layout.registry.providers.isEmpty {
            EmptyDashboardView { popover.isAddingAccount = true }
        } else if layout.displayGroups.isEmpty {
            Text("Every metric is hidden. Turn them back on in Accounts.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 22)
        } else {
            WidgetGroupedListView(
                reorderSpaceName: reorderSpaceName,
                reorderLift: $reorderLift
            )
        }
    }
}
