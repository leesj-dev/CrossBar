import CrossBarUsage
import Foundation

/// Something the Macs tell each other in days, of which only those that changed are sent.
public protocol LinkShareable: Codable, Equatable, Sendable {
    /// How many of them fit in one message.
    static var longestPiece: Int { get }
}

extension UsagePart: LinkShareable {
    public static var longestPiece: Int { 4_000 }
}

/// A session as the other Macs list it. Nothing of what was said in it is sent.
public struct LinkSession: LinkShareable {
    public static var longestPiece: Int { 1_000 }
    /// How many each Mac tells before anyone wants more.
    public static let first = 100
    private static let longestTitle = 200
    private static let longestHost = 100

    /// The tool's name in CrossBar, such as `claudeCode`.
    public var tool: String
    public var id: String
    public var title: String
    public var folder: String?
    /// In epoch seconds.
    public var lastActivity: Int
    public var isRunning: Bool
    /// The SSH host it runs on. An earlier version neither sends nor reads it.
    public var host: String?

    public init(tool: String, id: String, title: String, folder: String?, lastActivity: Int, isRunning: Bool, host: String? = nil) {
        self.tool = tool
        self.id = id
        self.title = String(title.prefix(Self.longestTitle))
        self.folder = folder
        self.lastActivity = lastActivity
        self.isRunning = isRunning
        self.host = host.map { String($0.prefix(Self.longestHost)) }
    }

    /// Which "day" it is in. A session stays in it, so that a change sends a few others again and not all.
    public var day: Int {
        // FNV-1a: Swift's own hash changes with every launch.
        Int(id.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 } & 0xff)
    }

    public init(from decoder: any Decoder) throws {
        var values = try decoder.unkeyedContainer()
        tool = try values.decode(String.self)
        id = try values.decode(String.self)
        title = try values.decode(String.self)
        folder = try values.decode(String?.self)
        lastActivity = try values.decode(Int.self)
        isRunning = try values.decode(Bool.self)
        host = values.isAtEnd ? nil : try values.decode(String?.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.unkeyedContainer()
        try values.encode(tool)
        try values.encode(id)
        try values.encode(title)
        try values.encode(folder)
        try values.encode(lastActivity)
        try values.encode(isRunning)
        if let host { try values.encode(host) }
    }
}

/// What this Mac used, by UTC day.
public typealias LinkUsage = LinkDays<UsagePart>
/// This Mac's newest sessions, by `LinkSession.day`.
public typealias LinkSessions = LinkDays<LinkSession>

/// What this Mac tells the others.
public struct LinkDays<Part: LinkShareable>: Equatable, Sendable {
    /// Those that changed.
    public var days: [Int: [Part]]
    /// Every day there is. The server forgets the others.
    public var allDays: [Int]

    public init(days: [Int: [Part]], allDays: [Int]) {
        self.days = days
        self.allDays = allDays
    }

    /// What changed since `sent`, or everything when nothing was.
    public init(_ days: [Int: [Part]], since sent: [Int: [Part]]?) {
        self.init(days: days.filter { sent?[$0.key] != $0.value }, allDays: days.keys.sorted())
    }

    /// The same in messages that aren't too long, by whole days.
    public func pieces() -> [LinkDays] {
        var pieces: [LinkDays] = []
        var length = 0
        for (day, parts) in days.sorted(by: { $0.key < $1.key }) {
            if pieces.isEmpty || length + parts.count > Part.longestPiece {
                pieces.append(LinkDays(days: [:], allDays: allDays))
                length = 0
            }
            pieces[pieces.count - 1].days[day] = parts
            length += parts.count
        }
        return pieces.isEmpty ? [self] : pieces
    }

    /// This and what changed after it.
    package func followed(by next: LinkDays) -> LinkDays {
        LinkDays(days: days.merging(next.days) { $1 }, allDays: next.allDays)
    }
}

extension LinkDays: Codable {
    private enum CodingKeys: String, CodingKey {
        case days
        case allDays = "all_days"
    }

    private struct Day: Codable {
        var day: Int
        var parts: [Part]

        init(day: Int, parts: [Part]) {
            self.day = day
            self.parts = parts
        }

        init(from decoder: any Decoder) throws {
            var pair = try decoder.unkeyedContainer()
            day = try pair.decode(Int.self)
            // Leaves out what only a newer CrossBar knows.
            parts = try pair.decode([Known<Part>].self).compactMap(\.value)
        }

        func encode(to encoder: any Encoder) throws {
            var pair = encoder.unkeyedContainer()
            try pair.encode(day)
            try pair.encode(parts)
        }
    }

    public init(from decoder: any Decoder) throws {
        let content = try decoder.container(keyedBy: CodingKeys.self)
        let days = try content.decode([Day].self, forKey: .days).map { ($0.day, $0.parts) }
        self.days = Dictionary(days) { _, last in last }
        allDays = try content.decode([Int].self, forKey: .allDays)
    }

    public func encode(to encoder: any Encoder) throws {
        var content = encoder.container(keyedBy: CodingKeys.self)
        try content.encode(days.sorted { $0.key < $1.key }.map { Day(day: $0.key, parts: $0.value) }, forKey: .days)
        try content.encode(allDays, forKey: .allDays)
    }
}

/// What the server tells about the usage of the other Macs.
public typealias LinkUsageNews = LinkDaysNews<UsagePart>

/// What the server tells about the other Macs.
public struct LinkDaysNews<Part: LinkShareable>: Codable, Equatable, Sendable {
    public struct Day: Codable, Equatable, Sendable {
        public var mac: String
        public var day: Int
        /// Empty when the day is gone.
        public var parts: [Part]

        public init(mac: String, day: Int, parts: [Part]) {
            self.mac = mac
            self.day = day
            self.parts = parts
        }

        private enum CodingKeys: String, CodingKey { case mac, day, parts }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            mac = try values.decode(String.self, forKey: .mac)
            day = try values.decode(Int.self, forKey: .day)
            // Leaves out what only a newer CrossBar knows.
            parts = try values.decode([Known<Part>].self, forKey: .parts).compactMap(\.value)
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

/// What this Mac knows about the others, by Mac and day.
public struct OtherMacsDays<Part: LinkShareable>: Codable, Equatable, Sendable {
    public private(set) var revision = ""
    public private(set) var macs: [String: [Int: [Part]]] = [:]

    public init() {}

    private enum CodingKeys: String, CodingKey { case revision, macs }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        revision = try values.decode(String.self, forKey: .revision)
        if Part.self == UsagePart.self {
            // Older caches may contain out-of-range usage alongside valid parts.
            let saved = try values.decode([String: [Int: [Known<Part>]]].self, forKey: .macs)
            macs = saved.mapValues { $0.mapValues { $0.compactMap(\.value) } }
        } else {
            macs = try values.decode([String: [Int: [Part]]].self, forKey: .macs)
        }
    }

    public mutating func take(_ news: LinkDaysNews<Part>) {
        if news.isAll { macs = [:] }
        for day in news.days {
            macs[day.mac, default: [:]][day.day] = day.parts.isEmpty ? nil : day.parts
            if macs[day.mac]?.isEmpty == true { macs[day.mac] = nil }
        }
        revision = news.revision
    }
}

/// Everything this Mac knows about the usage and the sessions of the others.
public struct OtherMacsContent: Codable, Equatable, Sendable {
    public var usage = OtherMacsDays<UsagePart>()
    public var sessions = OtherMacsDays<LinkSession>()

    public init() {}
}
