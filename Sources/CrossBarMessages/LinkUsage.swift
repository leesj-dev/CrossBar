import CrossBarUsage
import Foundation

/// What this Mac used, by UTC day.
public struct LinkUsage: Equatable, Sendable {
    /// Those that changed.
    public var days: [Int: [UsagePart]]
    /// Every day there is. The server forgets the others.
    public var allDays: [Int]

    public init(days: [Int: [UsagePart]], allDays: [Int]) {
        self.days = days
        self.allDays = allDays
    }

    /// The same in messages that aren't too long, by whole days.
    public func pieces(longest: Int = 4_000) -> [LinkUsage] {
        var pieces: [LinkUsage] = []
        var length = 0
        for (day, parts) in days.sorted(by: { $0.key < $1.key }) {
            if pieces.isEmpty || length + parts.count > longest {
                pieces.append(LinkUsage(days: [:], allDays: allDays))
                length = 0
            }
            pieces[pieces.count - 1].days[day] = parts
            length += parts.count
        }
        return pieces.isEmpty ? [self] : pieces
    }
}

extension LinkUsage: Codable {
    private enum CodingKeys: String, CodingKey {
        case days
        case allDays = "all_days"
    }

    private struct Day: Codable {
        var day: Int
        var parts: [UsagePart]

        init(day: Int, parts: [UsagePart]) {
            self.day = day
            self.parts = parts
        }

        init(from decoder: any Decoder) throws {
            var pair = try decoder.unkeyedContainer()
            day = try pair.decode(Int.self)
            parts = try pair.decode([Known<UsagePart>].self).compactMap(\.value)
        }

        func encode(to encoder: any Encoder) throws {
            var pair = encoder.unkeyedContainer()
            try pair.encode(day)
            try pair.encode(parts)
        }
    }

    public init(from decoder: any Decoder) throws {
        let usage = try decoder.container(keyedBy: CodingKeys.self)
        let days = try usage.decode([Day].self, forKey: .days).map { ($0.day, $0.parts) }
        self.days = Dictionary(days) { _, last in last }
        allDays = try usage.decode([Int].self, forKey: .allDays)
    }

    public func encode(to encoder: any Encoder) throws {
        var usage = encoder.container(keyedBy: CodingKeys.self)
        try usage.encode(days.sorted { $0.key < $1.key }.map { Day(day: $0.key, parts: $0.value) }, forKey: .days)
        try usage.encode(allDays, forKey: .allDays)
    }
}

/// What the server tells about the usage of the other Macs.
public struct LinkUsageNews: Codable, Equatable, Sendable {
    public struct Day: Codable, Equatable, Sendable {
        public var mac: String
        public var day: Int
        /// Empty when the day is gone.
        public var parts: [UsagePart]

        public init(mac: String, day: Int, parts: [UsagePart]) {
            self.mac = mac
            self.day = day
            self.parts = parts
        }

        private enum CodingKeys: String, CodingKey { case mac, day, parts }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            mac = try values.decode(String.self, forKey: .mac)
            day = try values.decode(Int.self, forKey: .day)
            // Leaves out a tool that only a newer CrossBar knows.
            parts = try values.decode([Known<UsagePart>].self, forKey: .parts).compactMap(\.value)
        }
    }

    public var revision: String
    public var isAll: Bool
    public var isLast: Bool
    public var days: [Day]

    public init(revision: String, isAll: Bool = false, isLast: Bool = true, days: [Day] = []) {
        self.revision = revision
        self.isAll = isAll
        self.isLast = isLast
        self.days = days
    }

    private enum CodingKeys: String, CodingKey {
        case revision, days
        case isAll = "is_all"
        case isLast = "is_last"
    }
}

/// The usage of the other Macs as far as this one knows it, by Mac and UTC day.
public struct OtherMacsUsage: Codable, Equatable, Sendable {
    public private(set) var revision = ""
    public private(set) var macs: [String: [Int: [UsagePart]]] = [:]

    public init() {}

    public mutating func take(_ news: LinkUsageNews) {
        if news.isAll { macs = [:] }
        for day in news.days {
            macs[day.mac, default: [:]][day.day] = day.parts.isEmpty ? nil : day.parts
            if macs[day.mac]?.isEmpty == true { macs[day.mac] = nil }
        }
        revision = news.revision
    }
}
