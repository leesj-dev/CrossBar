import CrossBarMessages
import CrossBarSystem
import Foundation

/// What moving the hub reads and writes.
extension Database {
    /// About 600 KB of samples per HTTP response.
    static let samplesAtOnce = 4000

    /// Where the hub went and when, if it did.
    func movedHub() throws -> (hub: MacAPI.Hub, token: String?, at: Int)? {
        try connection.first("SELECT id, name, origin, token, at FROM moved") { row in
            let hub = MacAPI.Hub(id: try row.text(0), name: try row.text(1), origin: try row.text(2))
            return (hub: hub, token: try row.textOrNil(3), at: try row.int(4))
        }
    }

    /// Forgets the Macs, and that the hub went elsewhere.
    func startOver() throws {
        try connection.transaction {
            try connection.run("DELETE FROM moved")
            try connection.run("DELETE FROM device WHERE mac IS NOT NULL")
        }
    }

    func copiedMacs() throws -> [HubArchive.Mac] {
        try connection.all("""
        SELECT mac, name, named_at, token_hash, created_at, last_seen_at FROM device
        WHERE mac IS NOT NULL ORDER BY created_at, id
        """) { row in
            HubArchive.Mac(
                id: try row.text(0), name: try row.text(1), namedAt: try row.int(2), tokenHash: hex(try row.blob(3)),
                createdAt: try row.int(4), lastSeenAt: try row.int(5))
        }
    }

    /// The readings since `since` after a place in their order, and the place where they stop unless that is the end.
    func copiedSamples(
        after place: (series: Int, time: Int), since: Int
    ) throws -> (samples: [HubArchive.Reading], next: (series: Int, time: Int)?) {
        var last: (series: Int, time: Int)?
        let samples = try connection.all("""
        SELECT account, resource, mac, fetched_at, used, limit_value, resets_at, window_seconds, plan, series
        FROM sample JOIN series ON series = id
        WHERE (series, fetched_at) > (?1, ?2) AND fetched_at >= ?3
        ORDER BY series, fetched_at LIMIT ?4
        """, [place.series, place.time, since, Self.samplesAtOnce]) { row in
            last = (try row.int(9), try row.int(3))
            return HubArchive.Reading(
                account: try row.text(0), resource: try row.text(1), mac: try row.text(2),
                sample: Sample(
                    fetchedAt: try row.int(3), used: try row.double(4), limit: try row.double(5), resetsAt: try row.intOrNil(6),
                    windowSeconds: try row.intOrNil(7), plan: try row.textOrNil(8)))
        }
        return (samples, samples.count == Self.samplesAtOnce ? last : nil)
    }

    func hasSessions() throws -> Bool {
        try connection.first("SELECT 1 FROM sessions WHERE parts <> '[]' LIMIT 1") { _ in true } ?? false
    }

    /// The days of usage or sessions after a revision, and the revision where they stop unless that is the end.
    func copiedDays(_ topic: SharedTopic, after revision: Int) throws -> (days: [HubArchive.Day], next: Int?) {
        var days: [HubArchive.Day] = []
        var length = 0
        var next: Int?
        try connection.forEach(
            "SELECT mac, day, parts, revision FROM \(topic.rawValue) WHERE revision > ?1 AND parts <> '[]' ORDER BY revision", [revision]
        ) { row in
            let parts = try row.text(2)
            length += parts.utf8.count
            // What isn't JSON would spoil the whole answer.
            let isJSON = (try? JSONSerialization.jsonObject(with: Data(parts.utf8), options: .fragmentsAllowed)) != nil
            days.append(HubArchive.Day(mac: try row.text(0), day: try row.int(1), parts: isJSON ? parts : "[]"))
            if length >= StoredSharedNews.longest { next = try row.int(3) }
            return next == nil
        }
        return (days, next)
    }

    private func copyMac(_ mac: HubArchive.Mac) throws {
        guard let hash = Secret.unhex(mac.tokenHash) else { return }
        try connection.run("""
        INSERT INTO device(id, name, named_at, mac, token_hash, role, created_at, last_seen_at, came)
        VALUES (?1, ?2, ?3, ?4, ?5, 'mac', ?6, ?7, 0)
        ON CONFLICT(mac) DO UPDATE SET name = excluded.name, named_at = excluded.named_at,
          token_hash = excluded.token_hash, created_at = excluded.created_at, last_seen_at = excluded.last_seen_at
        WHERE device.came = 0
        """, [Secret.uuid(), mac.name, mac.namedAt, mac.id, hash, mac.createdAt, mac.lastSeenAt])
    }

    /// The first page lists all the Macs except the two hubs, even when the list is empty.
    func copyMacs(_ macs: [HubArchive.Mac], from hub: String, excluding skipped: Set<String>) throws {
        let listed = Set(macs.map(\.id))
        for device in try devices() where !device.came {
            if let id = device.mac, id != hub, !listed.contains(id) { try removeDevice(device.id) }
        }
        for mac in macs where mac.id != hub && !skipped.contains(mac.id) { try copyMac(mac) }
    }

    func takeHistory(_ page: HubArchive, devices: [Device], known: Set<String>) throws {
        for reading in page.samples {
            try store(account: reading.account, resource: reading.resource, mac: reading.mac, reading.sample, onConflict: .keep)
        }
        guard !page.usage.isEmpty || !page.sessions.isEmpty else { return }
        // After a restart even a Mac that reported here has not yet sent a full report this time.
        let came = devices.reduce(into: [String: Bool]()) { result, device in
            if let mac = device.mac, !known.contains(mac) { result[mac] = device.came }
        }
        for (topic, days) in [(SharedTopic.usage, page.usage), (.sessions, page.sessions)] {
            for day in days {
                guard let keep = came[day.mac] else { continue }
                try write(topic, mac: day.mac, day: day.day, parts: day.parts, keepExisting: keep)
            }
        }
    }
}
