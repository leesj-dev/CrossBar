import CrossBarAccounts
import Foundation

/// The accounts the menu bar shows, each with its two main limits stacked beside its mark.
struct MenuBarContent: Equatable {
    struct Value: Equatable, Identifiable {
        let id: String
        let label: String
        let value: String
    }

    struct Account: Equatable, Identifiable {
        let card: AccountCard
        let values: [Value]

        var id: String { card.id }
    }

    /// One run of columns sharing a single mark: a lone account keeps its badge, merged accounts of one kind have none.
    struct Group: Equatable, Identifiable {
        let card: AccountCard
        let showsBadge: Bool
        let columns: [[Value]]

        var id: String { card.id }
        var hasBadge: Bool { showsBadge && card.badge != nil }
    }

    let accounts: [Account]
    /// Accounts of one kind that are checked together share a mark, with their limits side by side.
    var mergesSameKind: Bool = false

    /// Accounts in strip order. Merging gathers each kind's accounts where its first one stands.
    var groups: [Group] {
        guard mergesSameKind else {
            return accounts.map { Group(card: $0.card, showsBadge: true, columns: [$0.values]) }
        }
        var order: [ProviderKind] = []
        var byKind: [ProviderKind: [Account]] = [:]
        for account in accounts {
            if byKind[account.card.kind] == nil { order.append(account.card.kind) }
            byKind[account.card.kind, default: []].append(account)
        }
        return order.compactMap { kind in
            guard let members = byKind[kind], let first = members.first else { return nil }
            return Group(card: first.card, showsBadge: members.count == 1, columns: members.map(\.values))
        }
    }

    /// Nothing is checked, or no checked account has a reading yet: the menu bar shows the app icon.
    var isEmpty: Bool { accounts.isEmpty }

    var showsBadges: Bool { groups.contains(where: \.hasBadge) }

    var accessibilityText: String {
        accounts.map { account in
            let values = account.values.map { "\($0.label) \($0.value)" }.joined(separator: ", ")
            return "\(account.card.fullName) \(values)"
        }
        .joined(separator: "; ")
    }
}

@MainActor
enum MenuBarContentBuilder {
    /// `cards` is in dashboard order. An account without a reading of any shown limit is left out.
    static func build(
        cards: [AccountCard], hiddenAccountIDs: Set<String>,
        mergesSameKind: Bool = false,
        descriptors: (String) -> [MetricDescriptor], data: (MetricDescriptor) -> MetricReading
    ) -> MenuBarContent {
        let accounts = cards.filter { !hiddenAccountIDs.contains($0.id) }.compactMap { card -> MenuBarContent.Account? in
            let byKey = Dictionary(descriptors(card.id).map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            for keys in card.kind.menuBarKeySets {
                var values = keys.compactMap { key -> MenuBarContent.Value? in
                    guard let descriptor = byKey[key] else { return nil }
                    let reading = data(descriptor)
                    guard reading.hasData else { return nil }
                    return MenuBarContent.Value(id: descriptor.id, label: reading.title, value: reading.menuBarValue)
                }
                if !values.isEmpty {
                    // When agy omits the 5h bucket (e.g. weekly hit 100%), keep the 2-row slot with "-"
                    // so the account stays stacked at 9pt instead of jumping to a single 12pt figure.
                    if card.kind == .antigravity, keys == ["geminiPro", "geminiWeekly"], values.count == 1,
                       let session = byKey["geminiPro"], values[0].id != session.id {
                        values.insert(MenuBarContent.Value(id: session.id, label: session.title, value: "-"), at: 0)
                    }
                    return MenuBarContent.Account(card: card, values: values)
                }
            }
            return nil
        }
        return MenuBarContent(accounts: accounts, mergesSameKind: mergesSameKind)
    }
}
