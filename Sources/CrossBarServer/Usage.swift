import CrossBarMessages
import CrossBarUsage
import Foundation

/// What a Mac used, as it is kept: each day's parts are a JSON array that is stored and passed on unread, so that a tool
/// only a newer CrossBar knows isn't lost.
struct StoredUsage {
    /// Only the days that changed, each with the text of its array.
    fileprivate var days: [(day: Int, parts: String)] = []
    /// All days there are. The others are gone.
    fileprivate var allDays: Set<Int> = []

    init(_ usage: LinkUsage) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        for (day, parts) in usage.days.sorted(by: { $0.key < $1.key }) {
            // JSON has no number for an endless cost, and only such a part would fail here.
            guard let text = try? encoder.encode(parts.filter { $0.amount.cost.isFinite }) else { continue }
            days.append((day, String(decoding: text, as: UTF8.self)))
        }
        allDays = Set(usage.allDays)
    }

    /// Reads the body of `PUT /api/v1/mac/usage`. Throws `Failure.badRequest`.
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

struct StoredUsageNews {
    /// A message to the app may have 1 MiB. Its last day goes a little over this.
    static let longest = 700 * 1024

    var revision: String
    var isLast: Bool
    /// Whether this starts from nothing.
    fileprivate var isAll: Bool
    /// `parts` is the text of an array, empty when the day is gone.
    fileprivate var days: [(mac: String, day: Int, parts: String)]

    /// For this Mac's app.
    var shown: LinkUsageNews {
        let decoder = JSONDecoder()
        let days = days.map { day in
            // Leaves out a tool that only a newer CrossBar knows.
            let parts = (try? decoder.decode([Known<UsagePart>].self, from: Data(day.parts.utf8)))?.compactMap(\.value) ?? []
            return LinkUsageNews.Day(mac: day.mac, day: day.day, parts: parts)
        }
        return LinkUsageNews(revision: revision, isAll: isAll, isLast: isLast, days: days)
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
        let name = Secret.hex(Secret.hash(Secret.uuid()).prefix(8))
        try connection.run("INSERT INTO store(id) SELECT ?1 WHERE NOT EXISTS (SELECT 1 FROM store)", [name])
    }

    func storeUsage(_ usage: StoredUsage, mac: String) throws {
        try connection.transaction {
            for (day, parts) in usage.days { try writeUsage(mac: mac, day: day, parts: parts) }
            let known = try connection.all("SELECT day FROM usage WHERE mac = ?1 AND parts <> '[]'", [mac]) { try $0.int(0) }
            for day in known where !usage.allDays.contains(day) { try writeUsage(mac: mac, day: day, parts: "[]") }
        }
    }

    /// Forgets the usage of all but these Macs.
    func keepUsage(of macs: Set<String>) throws {
        try connection.transaction {
            let days = try connection.all("SELECT mac, day FROM usage WHERE parts <> '[]'") { (mac: try $0.text(0), day: try $0.int(1)) }
            for (mac, day) in days where !macs.contains(mac) { try writeUsage(mac: mac, day: day, parts: "[]") }
        }
    }

    private func storeID() throws -> String {
        guard let id = try connection.first("SELECT id FROM store", [], { try $0.text(0) }) else { throw SQLiteError.unexpectedValue }
        return id
    }

    private func lastUsage(besides mac: String) throws -> Int {
        try connection.first("SELECT revision FROM usage WHERE mac <> ?1 ORDER BY revision DESC LIMIT 1", [mac]) { try $0.int(0) } ?? 0
    }

    /// Changes with anything that another Mac than this one used.
    func usageRevision(for mac: String) throws -> String { "\(try storeID()).\(try lastUsage(besides: mac))" }

    /// What the other Macs used, as far as it changed since the revision `after`.
    func usageNews(for mac: String, after: String) throws -> StoredUsageNews {
        let store = try storeID()
        let last = try lastUsage(besides: mac)
        var known: Int?
        let parts = after.utf8.split(separator: UInt8(ascii: "."), maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2, parts[0].elementsEqual(store.utf8), let number = Int(String(Substring(parts[1]))) {
            if number >= 1, number <= last { known = number }
        }
        var days: [(mac: String, day: Int, parts: String)] = []
        var length = 0
        var revision = known ?? 0
        try connection.forEach(
            "SELECT mac, day, parts, revision FROM usage WHERE mac <> ?1 AND revision > ?2 ORDER BY revision", [mac, revision]
        ) { row in
            let text = try row.text(2)
            length += text.utf8.count
            days.append((try row.text(0), try row.int(1), JSON.isArray(text) ? text : "[]"))
            revision = try row.int(3)
            return length < StoredUsageNews.longest
        }
        return StoredUsageNews(revision: "\(store).\(revision)", isLast: revision == last, isAll: known == nil, days: days)
    }

    /// Stores one day's JSON array under the next revision, unless it is known like this.
    func writeUsage(mac: String, day: Int, parts: String) throws {
        try connection.run("""
            INSERT INTO usage(mac, day, parts, revision)
            VALUES (?1, ?2, ?3, (SELECT coalesce(max(revision), 0) + 1 FROM usage))
            ON CONFLICT DO UPDATE SET parts = excluded.parts, revision = excluded.revision
            WHERE parts <> excluded.parts
            """, [mac, day, parts])
    }
}
