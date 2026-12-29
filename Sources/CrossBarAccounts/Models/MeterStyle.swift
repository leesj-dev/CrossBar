import Foundation

package enum MeterStyle: String, Hashable, Sendable, CaseIterable {
    case used
    case remaining

    package var label: String {
        switch self {
        case .used: "Used"
        case .remaining: "Left"
        }
    }

    package mutating func toggle() {
        self = self == .used ? .remaining : .used
    }
}
