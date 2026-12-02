import SwiftUI

/// A limit's level as Apple's progress bar, with a tick where it would be at an even pace.
struct LevelIndicator: View {
    let fill: Double
    let severity: WidgetData.MeterSeverity
    var paceMark: Double?

    var body: some View {
        level
            .overlay {
                if let paceMark {
                    Capsule()
                        .fill(Theme.paceMark)
                        .frame(width: 2, height: 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .visualEffect { content, proxy in content.offset(x: proxy.size.width * paceMark - 1) }
                        .accessibilityHidden(true)
                }
            }
    }

    private var level: some View {
        ProgressView(value: min(max(fill, 0), 1))
            .progressViewStyle(.linear)
            .tint(Theme.severityColor(severity))
            .accessibilityHidden(true)
    }
}
