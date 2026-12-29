import CrossBarAccounts
import SwiftUI

/// Every account CrossBar has, whatever apps use it, and the button that adds one.
struct AccountListView: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @Environment(PopoverState.self) private var popover
    @Environment(LimitsStore.self) private var limitsStore
    let reorderSpaceName: String
    @Binding var reorderLift: ReorderLift?
    let frameStore: ReorderFrameStore

    @State private var draggedCardID: String?

    var body: some View {
        let cards = cards
        VStack(spacing: DashboardGrid.sectionSpacing) {
            if container.accounts.isListUnreadable {
                ProblemCard(message: "Couldn't read your accounts. Add them again.")
            } else if cards.isEmpty {
                ContentUnavailableView { Label("No Accounts", systemImage: "person.crop.circle") }
            } else {
                VStack(alignment: .leading, spacing: DashboardGrid.headerGap) {
                    Text("All Accounts")
                        .font(DashboardGrid.headerFont)
                        .padding(.horizontal, DashboardGrid.cardPadding)
                        .frame(height: DashboardGrid.headerHeight)
                    VStack(spacing: 0) {
                        ForEach(cards) { card in
                            accountRow(card)
                        }
                    }
                    .cardSurface()
                }
            }
            addAccountButton
        }
        .animation(Motion.spring, value: cards.map(\.id))
    }

    private var cards: [AccountCard] {
        layout.orderedCards()
    }

    private var addAccountButton: some View {
        Button { popover.accountSheet = .add } label: {
            Text("Add New Account")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }

    private func open(_ card: AccountCard) {
        withAnimation(Motion.navigation) { popover.accountPageID = card.id }
    }

    private func accountRow(_ card: AccountCard) -> some View {
        AccountListRow(
            card: card,
            problem: limitsStore.problem(for: card.id),
            grip: { ReorderGrip().highPriorityGesture(accountDragGesture(for: card)) },
            onOpen: { open(card) }
        )
        .contextMenu {
            Button("Rename") { container.renaming.begin(card.id) }
            Button("Edit Account…") { open(card) }
        }
        .opacity(draggedCardID == card.id ? 0 : 1)
        .reorderFrame(id: card.id, in: .named(reorderSpaceName))
    }

    private func accountDragGesture(for card: AccountCard) -> some Gesture {
        reorderDragGesture(
            id: card.id,
            coordinateSpaceName: reorderSpaceName,
            frameStore: frameStore,
            active: $draggedCardID,
            lift: $reorderLift,
            makeLift: { value in
                ReorderLift.make(
                    id: card.id,
                    preview: AnyView(AccountListRow(card: card, grip: { ReorderGrip() }).liftedRowSurface()),
                    value: value,
                    frames: frameStore.frames
                )
            },
            orderedIDs: { cards.map(\.id) },
            reorder: { layout.reorderCard(dragged: card.id, target: $0) }
        )
    }
}
