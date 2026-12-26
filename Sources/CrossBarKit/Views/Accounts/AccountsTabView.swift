import SwiftUI

/// The Accounts tab: which account each app on this Mac uses, and under it every account CrossBar has. An
/// account's page takes the place of both.
struct AccountsTabView: View {
    @Environment(AppContainer.self) private var container
    @Environment(PopoverState.self) private var popover
    let reorderSpaceName: String
    @Binding var reorderLift: ReorderLift?

    @State private var frameStore = ReorderFrameStore()

    /// How long a menu can go on naming a session that has ended since.
    private static let refreshInterval = Duration.seconds(10)

    var body: some View {
        ZStack(alignment: .top) {
            if let id = popover.customizeProviderID {
                AccountDetailView(
                    providerID: id,
                    reorderSpaceName: reorderSpaceName,
                    reorderLift: $reorderLift,
                    frameStore: frameStore
                )
                .transition(.move(edge: .trailing))
            } else {
                VStack(alignment: .leading, spacing: DashboardGrid.sectionSpacing) {
                    MacSeatsCard()
                    AccountListView(
                        reorderSpaceName: reorderSpaceName,
                        reorderLift: $reorderLift,
                        frameStore: frameStore
                    )
                }
                .transition(.move(edge: .leading))
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .onPreferenceChange(ReorderFramePreferenceKey.self) { frameStore.frames = $0 }
        // The apps can be signed in to another account while the tab is open.
        .task(id: popover.popoverShown) {
            while popover.popoverShown, !Task.isCancelled {
                await container.seats.refreshPlans()
                try? await Task.sleep(for: Self.refreshInterval)
            }
        }
    }
}
