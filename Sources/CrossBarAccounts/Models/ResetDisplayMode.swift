import Foundation

package enum ResetDisplayMode: String, Hashable, Sendable, CaseIterable {
    case relative
    case absolute

    package var label: String {
        switch self {
        case .relative: "Countdown"
        case .absolute: "Exact Time"
        }
    }

    package mutating func toggle() {
        self = self == .relative ? .absolute : .relative
    }
}
