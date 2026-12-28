import Foundation

/// The accounts the menu bar shows, each with its two main limits stacked beside its mark.
struct MenuBarContent: Equatable {
    struct Value: Equatable, Identifiable {
        let id: String
        let label: String
        let value: String
    }

    struct Account: Equatable, Identifiable {
        let provider: Provider
        let values: [Value]

        var id: String { provider.id }
    }

    /// One run of columns sharing a single mark: a lone account keeps its badge, merged accounts of one kind have none.
    struct Group: Equatable, Identifiable {
        let provider: Provider
        let showsBadge: Bool
        let columns: [[Value]]

        var id: String { provider.id }
        var hasBadge: Bool { showsBadge && provider.badge != nil }
    }

    let accounts: [Account]
    /// Accounts of one kind that are checked together share a mark, with their limits side by side.
    var mergesSameKind: Bool = false

    /// Accounts in strip order. Merging gathers each kind's accounts where its first one stands.
    var groups: [Group] {
        guard mergesSameKind else {
            return accounts.map { Group(provider: $0.provider, showsBadge: true, columns: [$0.values]) }
        }
        var order: [ProviderKind] = []
        var byKind: [ProviderKind: [Account]] = [:]
        for account in accounts {
            if byKind[account.provider.kind] == nil { order.append(account.provider.kind) }
            byKind[account.provider.kind, default: []].append(account)
        }
        return order.compactMap { kind in
            guard let members = byKind[kind], let first = members.first else { return nil }
            return Group(provider: first.provider, showsBadge: members.count == 1, columns: members.map(\.values))
        }
    }

    /// Nothing is checked, or no checked account has a reading yet: the menu bar shows the app icon.
    var isEmpty: Bool { accounts.isEmpty }

    var showsBadges: Bool { groups.contains(where: \.hasBadge) }

    var accessibilityText: String {
        accounts.map { account in
            let values = account.values.map { "\($0.label) \($0.value)" }.joined(separator: ", ")
            return "\(account.provider.fullName) \(values)"
        }
        .joined(separator: "; ")
    }
}

@MainActor
enum MenuBarContentBuilder {
    /// Candidate limit key sets an account shows in the menu bar, top to bottom.
    /// The first set that has at least one reading is used.
    static func shownKeySets(for kind: ProviderKind) -> [[String]] {
        switch kind {
        case .claude, .codex, .muse, .ollama, .opencodeGo, .zai:
            [["session", "weekly"]]
        case .antigravity:
            [["geminiPro", "geminiWeekly"], ["claude", "claudeWeekly"], ["argonWeekly"]]
        case .cursor:
            [["usage"], ["requests"], ["auto", "api"]]
        case .amp:
            [["agent", "free"], ["credits"]]
        case .copilot:
            [["premium"], ["orgCredits", "orgSpend"]]
        case .devin:
            [["daily", "weekly"]]
        case .grok:
            [["weekly"]]
        case .openrouter:
            [["balance", "keyLimit"]]
        }
    }

    /// `providers` is in dashboard order. An account without a reading of any shown limit is left out.
    static func build(
        providers: [Provider], hiddenAccountIDs: Set<String>,
        mergesSameKind: Bool = false,
        descriptors: (String) -> [WidgetDescriptor], data: (WidgetDescriptor) -> WidgetData
    ) -> MenuBarContent {
        let accounts = providers.filter { !hiddenAccountIDs.contains($0.id) }.compactMap { provider -> MenuBarContent.Account? in
            let byKey = Dictionary(descriptors(provider.id).map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            for keys in shownKeySets(for: provider.kind) {
                var values = keys.compactMap { key -> MenuBarContent.Value? in
                    guard let descriptor = byKey[key] else { return nil }
                    let reading = data(descriptor)
                    guard reading.hasData else { return nil }
                    return MenuBarContent.Value(id: descriptor.id, label: reading.title, value: reading.menuBarValue)
                }
                if !values.isEmpty {
                    // When agy omits the 5h bucket (e.g. weekly hit 100%), keep the 2-row slot with "-"
                    // so the account stays stacked at 9pt instead of jumping to a single 12pt figure.
                    if provider.kind == .antigravity, keys == ["geminiPro", "geminiWeekly"], values.count == 1,
                       let session = byKey["geminiPro"], values[0].id != session.id {
                        values.insert(MenuBarContent.Value(id: session.id, label: session.title, value: "-"), at: 0)
                    }
                    return MenuBarContent.Account(provider: provider, values: values)
                }
            }
            return nil
        }
        return MenuBarContent(accounts: accounts, mergesSameKind: mergesSameKind)
    }
}
