import Foundation

enum WidgetDisplayMode: String, Hashable, Sendable, CaseIterable {
    case used
    case remaining

    var label: String {
        switch self {
        case .used: "Used"
        case .remaining: "Left"
        }
    }

    mutating func toggle() {
        self = self == .used ? .remaining : .used
    }
}
