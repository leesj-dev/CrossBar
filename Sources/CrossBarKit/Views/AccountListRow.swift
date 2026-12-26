import SwiftUI

struct AccountListRow<Grip: View>: View {
    let provider: Provider
    /// Why the account needs the user. Its page says it in full and offers to sign in again.
    var problem: String?
    @ViewBuilder var grip: Grip
    var onOpen: () -> Void = {}

    @Environment(AccountRenameStore.self) private var renaming: AccountRenameStore?

    var body: some View {
        HStack(spacing: 10) {
            grip

            HStack(spacing: 8) {
                ProviderIcon(id: provider.icon, side: 18)
                Text(provider.displayName)
                    .foregroundStyle(.primary)
                    .layoutPriority(1)
                if let renaming, let edit = renaming.edit, edit.providerID == provider.id {
                    InlineRenameField(renaming: renaming, edit: edit)
                } else if let accountLabel = provider.labelBesideName {
                    Text(accountLabel)
                        .foregroundStyle(.secondary)
                        .truncationMode(provider.isNamedByEmail ? .middle : .tail)
                        .concealingAccountName(of: provider)
                }
                Spacer(minLength: 0)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { onOpen() }

            if let problem {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.notice)
                    .hoverTooltip(problem)
                    .accessibilityLabel(problem)
            }

            Button(action: onOpen) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open \(provider.fullName)")
        }
        .padding(.horizontal, 12)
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
