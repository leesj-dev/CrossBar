import CrossBarAccounts
import SwiftUI

/// A limit's level, with a tick where it would be at an even pace. Drawn here because `ProgressView`
/// animates only when its value rises.
struct LevelIndicator: View {
    let fill: Double
    let severity: MetricReading.MeterSeverity
    var paceMark: Double?

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Theme.meterTrack)
                Capsule()
                    .fill(Theme.severityColor(severity))
                    .frame(width: width * min(max(fill, 0), 1))
            }
            .clipShape(Capsule())
            .overlay(alignment: .leading) {
                if let paceMark {
                    Capsule()
                        .fill(Theme.paceMark)
                        .frame(width: 2, height: 12)
                        .offset(x: width * paceMark - 1)
                }
            }
        }
        .frame(height: 6)
        .animation(Motion.spring, value: fill)
        .animation(Motion.spring, value: paceMark)
        .accessibilityHidden(true)
    }
}
