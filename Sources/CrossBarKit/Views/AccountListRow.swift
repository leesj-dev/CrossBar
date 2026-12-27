import SwiftUI

/// The mark at the end of every row in the Accounts tab. One width, whatever the symbol, so the account names
/// before it end on one line in both cards.
struct AccountRowChevron: View {
    let symbol: String
    let size: CGFloat

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size, weight: .semibold))
            .frame(width: 10, alignment: .trailing)
    }
}

struct AccountListRow<Grip: View>: View {
    let provider: Provider
    /// Why the account needs the user. Its page says it in full and offers to sign in again.
    var problem: String?
    @ViewBuilder var grip: Grip
    var onOpen: () -> Void = {}

    @Environment(AccountRenameStore.self) private var renaming: AccountRenameStore?

    var body: some View {
        HStack(spacing: Theme.Spacing.s) {
            grip

            HStack(spacing: Theme.Spacing.m) {
                ProviderIcon(id: provider.icon, side: 18)
                Text(provider.displayName)
                    .foregroundStyle(.primary)
                    .layoutPriority(1)
                if let problem {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.notice)
                        .hoverTooltip(problem)
                        .accessibilityLabel(problem)
                }
                Group {
                    if let renaming, let edit = renaming.edit, edit.providerID == provider.id {
                        InlineRenameField(renaming: renaming, edit: edit)
                            .multilineTextAlignment(.trailing)
                    } else if let accountLabel = provider.labelBesideName {
                        Text(accountLabel)
                            .foregroundStyle(.secondary)
                            .truncationMode(provider.isNamedByEmail ? .middle : .tail)
                            .concealingAccountName(of: provider)
                    } else {
                        Color.clear.frame(height: 0)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .lineLimit(1)
            .frame(minHeight: 22)
            .contentShape(Rectangle())
            .onTapGesture { onOpen() }

            Button(action: onOpen) {
                AccountRowChevron(symbol: "chevron.right", size: 12)
                    .foregroundStyle(.tertiary)
                    .frame(height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // As close to the name as the menu's chevron is in the card above.
            .padding(.leading, Theme.Spacing.xs - Theme.Spacing.s)
            .accessibilityLabel("Open \(provider.fullName)")
        }
        .padding(.horizontal, DashboardGrid.cardPadding)
        .padding(.vertical, PanelMetrics.controlRowPadding)
    }
}

struct ReorderGrip: View {
    var body: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.tertiary)
            .frame(width: 16, height: 22)
            .contentShape(Rectangle())
    }
}
