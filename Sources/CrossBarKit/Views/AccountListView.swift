import SwiftUI

/// Every account CrossBar has, whatever apps use it, and the button that adds one.
struct AccountListView: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @Environment(PopoverState.self) private var popover
    @Environment(WidgetDataStore.self) private var dataStore
    let reorderSpaceName: String
    @Binding var reorderLift: ReorderLift?
    let frameStore: ReorderFrameStore

    @State private var activeProviderID: String?

    var body: some View {
        let providers = directProviders
        VStack(spacing: PanelMetrics.sectionSpacing) {
            if providers.isEmpty {
                ContentUnavailableView { Label("No Accounts", systemImage: "person.crop.circle") }
            } else {
                VStack(alignment: .leading, spacing: DashboardGrid.headerGap) {
                    Text("All Accounts")
                        .font(DashboardGrid.headerFont)
                        .padding(.horizontal, DashboardGrid.cardPadding)
                        .frame(height: DashboardGrid.headerHeight)
                    VStack(spacing: 0) {
                        ForEach(providers) { provider in
                            accountRow(provider)
                        }
                    }
                    .cardSurface()
                }
            }
            addAccountButton
        }
        .animation(Motion.spring, value: providers.map(\.id))
    }

    private var directProviders: [Provider] {
        layout.orderedProviders()
    }

    private var addAccountButton: some View {
        Button { popover.isAddingAccount = true } label: {
            Text("Add New Account")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }

    private func open(_ provider: Provider) {
        withAnimation(Motion.navigation) { popover.customizeProviderID = provider.id }
    }

    private func accountRow(_ provider: Provider) -> some View {
        AccountListRow(
            provider: provider,
            problem: dataStore.problem(for: provider.id),
            grip: { ReorderGrip().highPriorityGesture(accountDragGesture(for: provider)) },
            onOpen: { open(provider) }
        )
        .contextMenu {
            Button("Rename") { container.renaming.begin(provider.id) }
            Button("Edit Account…") { open(provider) }
        }
        .opacity(activeProviderID == provider.id ? 0 : 1)
        .reorderFrame(id: provider.id, in: .named(reorderSpaceName))
    }

    private func accountDragGesture(for provider: Provider) -> some Gesture {
        reorderDragGesture(
            id: provider.id,
            coordinateSpaceName: reorderSpaceName,
            frameStore: frameStore,
            active: $activeProviderID,
            lift: $reorderLift,
            makeLift: { value in
                ReorderLift.make(
                    id: provider.id,
                    preview: AnyView(AccountListRow(provider: provider, grip: { ReorderGrip() }).liftedRowSurface()),
                    value: value,
                    frames: frameStore.frames
                )
            },
            orderedIDs: { directProviders.map(\.id) },
            reorder: { layout.reorderProvider(dragged: provider.id, target: $0) }
        )
    }
}
