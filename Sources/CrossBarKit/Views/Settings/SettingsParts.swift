import SwiftUI

/// A row's title followed by an info icon that shows what the row does on hover.
struct SettingsTitle: View {
    let title: String
    let info: String

    init(_ title: String, info: String) {
        self.title = title
        self.info = info
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
            Image(systemName: "info.circle")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .hoverTooltip(info)
        }
    }
}

/// A sentence under a section: something that needs the user, unless `isInfo`.
struct SettingsNote: View {
    let text: LocalizedStringKey
    let isInfo: Bool

    init(_ text: String, isInfo: Bool = false) {
        self.text = LocalizedStringKey(text)
        self.isInfo = isInfo
    }

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(isInfo ? AnyShapeStyle(.secondary) : Theme.notice)
            .fixedSize(horizontal: false, vertical: true)
    }
}
