import CrossBarMessages
import CrossBarSystem
import CrossBarUsage
import Foundation

/// What the Macs tell each other. The raw value names the table.
enum SharedTopic: String, CaseIterable {
    /// By days since 1970 in UTC.
    case usage
    /// Titles and folders of the sessions, by `LinkSession.day`.
    case sessions
}

/// What a Mac tells, as it is kept: each day's parts are a JSON array that is stored and passed on unread, so that what
/// only a newer CrossBar knows isn't lost.
struct StoredShared {
    /// Only the days that changed, each with the text of its array.
    fileprivate var days: [(day: Int, parts: String)] = []
    /// All days there are. The others are gone.
    fileprivate var allDays: Set<Int> = []

    init(_ usage: LinkUsage) {
        // JSON has no number for an endless cost, and only such a part would fail.
        self.init(usage.days.mapValues { $0.filter(\.amount.cost.isFinite) }, allDays: usage.allDays)
    }

    init(_ sessions: LinkSessions) { self.init(sessions.days, allDays: sessions.allDays) }

    private init(_ parts: [Int: [some Encodable]], allDays: [Int]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        for (day, parts) in parts.sorted(by: { $0.key < $1.key }) {
            guard let text = try? encoder.encode(parts) else { continue }
            days.append((day, String(decoding: text, as: UTF8.self)))
        }
        self.allDays = Set(allDays)
    }

    /// Reads the body of `PUT /api/v1/mac/usage` or `/sessions`. Throws `Failure.badRequest`.
    init(body: Data) throws {
        guard let usage = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let changed = usage["days"] as? [[Any]],
              let allDays = usage["all_days"] as? [Int]
        else { throw Failure.badRequest }
        days = try changed.map { pair in
            guard pair.count == 2, let day = pair[0] as? Int else { throw Failure.badRequest }
            return (day, try JSON.text(of: pair[1]))
        }
        self.allDays = Set(allDays)
    }
}

struct StoredSharedNews {
    /// Target size for the days in one HTTP response. The last day can take it over the limit.
    static let longest = 700 * 1024

    var revision: String
    var isLast: Bool
    /// Whether this starts from nothing.
    fileprivate var isAll: Bool
    /// `parts` is the text of an array, empty when the day is gone.
    fileprivate var days: [(mac: String, day: Int, parts: String)]

    /// For this Mac's app.
    func shown<Part>() -> LinkDaysNews<Part> {
        let days = days.map { LinkDaysNews<Part>.Day(mac: $0.mac, day: $0.day, parts: Self.read($0.parts)) }
        return LinkDaysNews(revision: revision, isAll: isAll, isLast: isLast, days: days)
    }

    /// The parts in the text of an array, without what only a newer CrossBar knows.
    fileprivate static func read<Part: Decodable>(_ parts: String) -> [Part] {
        (try? JSONDecoder().decode([Known<Part>].self, from: Data(parts.utf8)))?.compactMap(\.value) ?? []
    }

    /// The answer for another Mac, `{"revision":…,"is_all":…,"is_last":…,"days":[{"mac":…,"day":…,"parts":[…]}]}`.
    func reply() throws -> Reply {
        func quoted(_ text: String) throws -> String { String(decoding: try JSON.encoder.encode(text), as: UTF8.self) }
        let days = try days.map { #"{"mac":\#(try quoted($0.mac)),"day":\#($0.day),"parts":\#($0.parts)}"# }
        let head = #""revision":\#(try quoted(revision)),"is_all":\#(isAll),"is_last":\#(isLast)"#
        var reply = try Reply.json(200, [String: String]())
        reply.body = Data(#"{\#(head),"days":[\#(days.joined(separator: ","))]}"#.utf8)
        return reply
    }
}

extension Database {
    /// Names the database, so that a Mac notices when there is a new one. Does nothing once it has a name.
    func nameStore() throws {
        let name = hex(Secret.hash(Secret.uuid()).prefix(8))
        try connection.run("INSERT INTO store(id) SELECT ?1 WHERE NOT EXISTS (SELECT 1 FROM store)", [name])
    }

    func store(_ topic: SharedTopic, _ shared: StoredShared, mac: String) throws {
        try connection.transaction {
            for (day, parts) in shared.days { try write(topic, mac: mac, day: day, parts: parts) }
            let known = try connection.all("SELECT day FROM \(topic.rawValue) WHERE mac = ?1 AND parts <> '[]'", [mac]) { try $0.int(0) }
            for day in known where !shared.allDays.contains(day) { try write(topic, mac: mac, day: day, parts: "[]") }
        }
    }

    /// Forgets this of all but these Macs. Call inside the transaction that updates the list.
    func keep(_ topic: SharedTopic, of macs: Set<String>) throws {
        let days = try connection.all("SELECT mac, day FROM \(topic.rawValue) WHERE parts <> '[]'") {
            (mac: try $0.text(0), day: try $0.int(1))
        }
        for (mac, day) in days where !macs.contains(mac) { try write(topic, mac: mac, day: day, parts: "[]") }
        if topic == .usage { readUsage = readUsage.filter { macs.contains($0.key) } }
    }

    /// What a Mac used on the UTC days `from` through `to`. Days before `recent` are not kept in memory.
    func usage(of mac: String, from: Int, to: Int, recent: Int) throws -> [UsagePart] {
        var known = readUsage[mac, default: [:]].filter { $0.key >= recent }
        let days = try connection.all(
            "SELECT day, revision, parts FROM usage WHERE mac = ?1 AND day BETWEEN ?2 AND ?3 ORDER BY day", [mac, from, to]
        ) { row -> [UsagePart] in
            let (day, revision) = (try row.int(0), try row.int(1))
            if let known = known[day], known.revision == revision { return known.parts }
            let parts: [UsagePart] = StoredSharedNews.read(try row.text(2))
            if day >= recent { known[day] = (revision, parts) }
            return parts
        }
        readUsage[mac] = known
        return days.flatMap(\.self)
    }

    private func storeID() throws -> String {
        guard let id = try connection.first("SELECT id FROM store", [], { try $0.text(0) }) else { throw SQLiteError.unexpectedValue }
        return id
    }

    private func lastRevision(_ topic: SharedTopic, besides mac: String) throws -> Int {
        try connection.first("SELECT revision FROM \(topic.rawValue) WHERE mac <> ?1 ORDER BY revision DESC LIMIT 1", [mac]) {
            try $0.int(0)
        } ?? 0
    }

    /// Changes with anything of another Mac than this one.
    func revision(_ topic: SharedTopic, for mac: String) throws -> String { "\(try storeID()).\(try lastRevision(topic, besides: mac))" }

    /// What is new on the other Macs since the revision `after`.
    func news(_ topic: SharedTopic, for mac: String, after: String) throws -> StoredSharedNews {
        let store = try storeID()
        let last = try lastRevision(topic, besides: mac)
        var known: Int?
        let parts = after.utf8.split(separator: UInt8(ascii: "."), maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2, parts[0].elementsEqual(store.utf8), let number = Int(String(Substring(parts[1]))) {
            if number >= 1, number <= last { known = number }
        }
        var days: [(mac: String, day: Int, parts: String)] = []
        var length = 0
        var revision = known ?? 0
        try connection.forEach(
            "SELECT mac, day, parts, revision FROM \(topic.rawValue) WHERE mac <> ?1 AND revision > ?2 ORDER BY revision", [mac, revision]
        ) { row in
            let text = try row.text(2)
            length += text.utf8.count
            days.append((try row.text(0), try row.int(1), JSON.isArray(text) ? text : "[]"))
            revision = try row.int(3)
            return length < StoredSharedNews.longest
        }
        return StoredSharedNews(revision: "\(store).\(revision)", isLast: revision == last, isAll: known == nil, days: days)
    }

    /// Stores one day's JSON array under the next revision, unless it is known like this.
    func write(_ topic: SharedTopic, mac: String, day: Int, parts: String, keepExisting: Bool = false) throws {
        try connection.run("""
        INSERT INTO \(topic.rawValue)(mac, day, parts, revision)
        VALUES (?1, ?2, ?3, (SELECT coalesce(max(revision), 0) + 1 FROM \(topic.rawValue)))
        ON CONFLICT DO UPDATE SET parts = excluded.parts, revision = excluded.revision
        WHERE ?4 = 0 AND parts <> excluded.parts
        """, [mac, day, parts, keepExisting ? 1 : 0])
    }
}
