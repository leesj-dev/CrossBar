import Foundation

/// An account's main limits in one line, for a menu item: "Session 42% left · Weekly 90% left".
@MainActor
enum LimitSummary {
    /// The limits the menu bar would show, always as what is left, whatever the meters are set to. Nil before
    /// the account's first reading.
    static func text(
        for provider: Provider, descriptors: (String) -> [WidgetDescriptor], data: (WidgetDescriptor) -> WidgetData
    ) -> String? {
        let content = MenuBarContentBuilder.build(
            providers: [provider], hiddenAccountIDs: [], descriptors: descriptors,
            data: {
                var reading = data($0)
                reading.displayMode = .remaining
                return reading
            })
        let parts = (content.accounts.first?.values ?? []).filter { $0.value != "-" }.map { "\($0.label) \($0.value) left" }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
