import SwiftUI

/// The text and arrow of the small menus above a list or a chart.
struct MenuLabel: View {
    let title: String

    var body: some View {
        HStack(spacing: 4) {
            Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.middle)
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold)).foregroundStyle(.secondary)
        }
    }
}
