import Foundation

/// What the app shows an account as: its provider's name and mark, and the account's own name.
package struct AccountCard: Identifiable, Hashable {
    package let id: String
    package let kind: ProviderKind
    package var accountLabel: String?
    var organization: String?
    /// The GHE.com domain a Copilot account signs in at; github.com accounts have none.
    package var domain: String?
    package var antigravityProfileID: UUID?
    package var needsAntigravitySignIn: Bool { kind == .antigravity && antigravityProfileID == nil }
    /// The letter of the account's name on its menu bar mark. `CardRegistry` sets it for every account of a kind with several.
    package var badge: String?
    package var isEnabled = true

    package var displayName: String { kind.displayName }
    package var icon: String { kind.rawValue }
    package var links: [ProviderLink] { kind.links }

    package var organizationBillingPage: URL? {
        organization.map { URL(string: "https://github.com/organizations")!.appending(components: $0, "settings", "billing") }
    }

    package var accountName: String {
        guard let accountLabel, !accountLabel.isEmpty else { return displayName }
        return kind.accountName(accountLabel)
    }

    package var fullName: String {
        guard let label = labelBesideName else { return displayName }
        return "\(displayName) · \(kind.accountName(label))"
    }

    package var labelBesideName: String? {
        guard let accountLabel, !accountLabel.isEmpty,
              accountLabel.caseInsensitiveCompare(displayName) != .orderedSame else { return nil }
        return accountLabel
    }
}

extension AccountCard {
    init(account: Account) {
        self.init(
            id: account.cardID, kind: account.kind, accountLabel: account.label, organization: account.organization,
            domain: account.domain, antigravityProfileID: account.antigravityProfile?.id,
            isEnabled: account.isEnabled
        )
    }
}

package struct ProviderLink: Hashable {
    package let label: String
    package let url: URL
}
