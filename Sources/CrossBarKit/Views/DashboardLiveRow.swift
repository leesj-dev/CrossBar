import CrossBarAccounts
import SwiftUI

struct DashboardLiveRow: View {
    let line: DashboardLine
    var resetClaim: ResetClaimService?
    var onToggleMeterStyle: (() -> Void)?
    var onToggleResetDisplay: (() -> Void)?

    @Environment(\.reduceAnimations) private var reduceAnimations
    @State private var hover = HoverPopoverState()

    var body: some View {
        Group {
            if line.data.resetsAt != nil || !line.data.expiriesAt.isEmpty {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    row(now: context.date)
                }
            } else {
                row(now: Date())
            }
        }
        .onDisappear { hover.dismiss() }
    }

    private func row(now: Date) -> some View {
        DashboardMetricRow(
            model: line.data.dashboardRow(now: now),
            onToggleMeterStyle: line.data.hasMeterStyleToggle ? onToggleMeterStyle : nil,
            onToggleResetDisplay: onToggleResetDisplay,
            paceTooltip: line.data.paceTooltip(now: now),
            valueTooltip: line.data.meterStyleTooltip,
            resetTooltip: line.data.resetTooltip(now: now),
            figure: figure
        )
    }

    private var figure: (AnyView) -> AnyView {
        if line.data.showsResetExpiries { return { AnyView(hoverTrigger($0) { resetsDetail }) } }
        return { $0 }
    }

    private func hoverTrigger(_ figure: AnyView, @ViewBuilder detail: @escaping () -> some View) -> some View {
        let lit = hover.overInline || hover.isPresented
        return Button(action: hover.openDetails) { figure }
            .buttonStyle(.plain)
            .accessibilityHint("Show details")
            .hoverHighlight(lit)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active = phase { hover.inlineHover(true) } else { hover.inlineHover(false) }
            }
            .motionAwareHoverPopover(
                isPresented: Binding(
                    get: { hover.isPresented },
                    // A click-outside dismiss removes the detail view without an `.ended` hover event,
                    // so a plain assignment would strand the hover bookkeeping and block future hides.
                    set: { if !$0 { hover.dismiss() } }
                ),
                reduceAnimations: reduceAnimations,
                content: detail
            )
    }

    private var resetsDetail: some View {
        RateLimitResetsDetail(
            count: line.data.resetCreditCount,
            expiries: line.data.expiriesAt,
            items: resetClaim?.items ?? [],
            showsActions: hover.openedExplicitly,
            onPinChange: { pinned in hover.setPinned(pinned) },
            onResetPress: { hover.resetPressed() },
            claim: resetClaim.map { service in
                { item, requestID in await service.claim(item, requestID: requestID) }
            }
        )
        .padding(.vertical, 14)
        .onContinuousHover { phase in
            if case .active = phase { hover.detailHover(true) } else { hover.detailHover(false) }
        }
    }
}
