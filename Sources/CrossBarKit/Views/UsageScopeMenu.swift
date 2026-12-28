import SwiftUI

/// Chooses between all Macs and one of them. Only there when another Mac has told its usage.
struct UsageScopeMenu: View {
    let history: UsageHistoryStore

    var body: some View {
        if !history.otherMacs.isEmpty {
            Menu {
                option(.allMacs)
                Divider()
                option(.thisMac)
                ForEach(history.otherMacs) { option(.mac($0.id)) }
            } label: {
                HStack(spacing: 4) {
                    Text(title(history.scope)).font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(.secondary)
                }
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .accessibilityLabel("Device")
            .accessibilityValue(title(history.scope))
        }
    }

    private func option(_ scope: UsageScope) -> some View {
        Button {
            history.scope = scope
        } label: {
            if scope == history.scope { Label(title(scope), systemImage: "checkmark") } else { Text(title(scope)) }
        }
    }

    private func title(_ scope: UsageScope) -> String {
        switch scope {
        case .allMacs: "All Devices"
        case .thisMac: "This Mac"
        case .mac(let id): history.otherMacs.first { $0.id == id }?.name ?? "Other Mac"
        }
    }
}
