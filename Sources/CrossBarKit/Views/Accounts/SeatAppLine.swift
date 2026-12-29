import CrossBarAccounts
import CrossBarSeats
import SwiftUI

/// The first line of an app's row in a Mac's card: the app, and the account it uses or is being changed to.
struct SeatAppLine: View {
    let row: SeatRow
    /// The title of the account the app is being changed to.
    let target: String?
    let hasMenu: Bool
    /// One change runs at a time on a Mac.
    let isMenuDisabled: Bool
    /// Says which Mac, for an app that isn't on this one.
    var labelSuffix = ""
    let choose: (SeatChoice) -> Void

    /// The notes under an app line up with its name.
    static let iconSide: CGFloat = 18
    static let iconGap = Theme.Spacing.m

    var body: some View {
        HStack(spacing: Self.iconGap) {
            ProviderIcon(id: row.app.provider, side: Self.iconSide)
                .accessibilityHidden(true)
            Text(row.app.displayName)
                .lineLimit(1)
                .fixedSize()
            Spacer(minLength: 0)
            account
        }
        .frame(minHeight: 22)
    }

    @ViewBuilder
    private var account: some View {
        if let target {
            HStack(spacing: Theme.Spacing.s) {
                MotionAwareProgressView(controlSize: .mini)
                Text(target)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .accessibilityElement()
            .accessibilityLabel("Changing \(row.app.displayName)\(labelSuffix) to \(target)")
        } else if hasMenu {
            Menu {
                SeatMenuItems(row: row, choose: choose)
            } label: {
                HStack(spacing: Theme.Spacing.xs) {
                    accountName
                    AccountRowChevron(symbol: "chevron.down", size: 9)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .disabled(isMenuDisabled)
            .accessibilityLabel("\(row.app.displayName) Account\(labelSuffix)")
            .accessibilityValue(row.currentText)
        } else {
            accountName
        }
    }

    private var accountName: some View {
        Text(row.currentText)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(row.currentText.contains("@") ? .middle : .tail)
            .concealingAccountName(row.current.contains(where: \.isPrivate))
    }
}

extension SeatRow {
    var currentText: String {
        guard current.isEmpty else { return current.map(\.text).joined(separator: ", ") }
        return problem == nil ? "Not signed in" : "Unknown"
    }
}

extension LimitSummary {
    /// What is left of each account's limits, for the menus of the Macs' cards.
    @MainActor
    static func reader(_ layout: LayoutStore, _ limitsStore: LimitsStore) -> (AccountCard) -> String? {
        { text(for: $0, descriptors: layout.registry.descriptors(for:), data: limitsStore.data(for:)) }
    }
}
