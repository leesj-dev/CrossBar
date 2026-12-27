import CrossBarUsage

/// What another Mac used, under the name it goes by.
struct OtherMacUsage: Equatable, Identifiable {
    let id: String
    let name: String
    /// By UTC day.
    let days: [Int: [UsagePart]]
}

/// Whose usage the Usage and Models tabs show.
enum UsageScope: Hashable {
    case allMacs
    case thisMac
    case mac(String)

    static let key = "crossbar.usage.scope"

    init(saved: String?) {
        self = switch saved {
        case nil, "all": .allMacs
        case "this": .thisMac
        case let id?: .mac(id)
        }
    }

    var saved: String {
        switch self {
        case .allMacs: "all"
        case .thisMac: "this"
        case .mac(let id): id
        }
    }
}
