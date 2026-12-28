import CrossBarMessages
import Foundation

/// A part of everything the new hub needs. Its JSON is the same as the one of earlier versions, which can be on the
/// other side.
struct HubArchive: Equatable {
    /// A Mac as it is copied. Its token stays unknown here too: this is only its hash.
    struct Mac: Codable, Equatable {
        var id: String
        var name: String
        var namedAt: Int
        var tokenHash: String
        var createdAt: Int
        var lastSeenAt: Int

        private enum CodingKeys: String, CodingKey {
            case id, name
            case namedAt = "named_at"
            case tokenHash = "token_hash"
            case createdAt = "created_at"
            case lastSeenAt = "last_seen_at"
        }
    }

    /// An array of 9 values, some of them null.
    struct Reading: Equatable {
        var account: String
        var resource: String
        var mac: String
        var sample: Sample
    }

    /// `[mac, day, parts]`
    struct Day: Equatable {
        var mac: String
        var day: Int
        /// JSON that is stored and passed on without being understood.
        var parts: String
    }

    /// Whether phones can connect to this hub, so they can to the next.
    var phone: Bool
    var macs: [Mac] = []
    var samples: [Reading] = []
    var usage: [Day] = []
    /// Missing from an earlier version.
    var sessions: [Day] = []
    /// What to ask for next. Nil after the last part.
    var next: String?

    /// The answer with this part, with each day's parts as they are stored.
    func reply() throws -> Reply {
        struct Rest: Encodable {
            var archive: HubArchive

            private enum CodingKeys: String, CodingKey { case phone, macs, samples, next }

            func encode(to encoder: any Encoder) throws {
                var values = encoder.container(keyedBy: CodingKeys.self)
                try values.encode(archive.phone, forKey: .phone)
                try values.encode(archive.macs, forKey: .macs)
                try values.encode(archive.samples, forKey: .samples)
                // Null rather than missing.
                try values.encode(archive.next, forKey: .next)
            }
        }
        var reply = try Reply.json(200, Rest(archive: self))
        func list(_ days: [Day]) throws -> Data {
            let days = try days.map { day in
                var text = Data("[".utf8)
                text += try JSON.encoder.encode(day.mac)
                text += Data(",\(day.day),\(day.parts)]".utf8)
                return text
            }
            return Data("[".utf8) + Data(days.joined(separator: Data(",".utf8))) + Data("]".utf8)
        }
        reply.body.removeLast()
        reply.body += Data(#","usage":"#.utf8) + (try list(usage))
        // Left out when there are none, as an earlier version writes it.
        if !sessions.isEmpty { reply.body += Data(#","sessions":"#.utf8) + (try list(sessions)) }
        reply.body += Data("}".utf8)
        return reply
    }
}

extension HubArchive {
    /// Reads a page. Each day's parts are turned back into text without being understood, so that parts that only a
    /// newer CrossBar knows are kept.
    init(page: Data) throws {
        struct Rest: Decodable {
            var phone: Bool
            var macs: [Mac]
            var samples: [Reading]
            var next: String?
        }
        let rest = try JSONDecoder().decode(Rest.self, from: page)
        let object = try JSONSerialization.jsonObject(with: page) as? [String: Any]
        guard let days = object?["usage"] as? [[Any]] else { throw Failure.badRequest }
        func read(_ days: [[Any]]) throws -> [Day] {
            try days.map { day in
                guard day.count == 3, let mac = day[0] as? String, let number = day[1] as? Int else { throw Failure.badRequest }
                // What isn't an array counts as nothing used, rather than stopping the move.
                return Day(mac: mac, day: number, parts: (try? JSON.text(of: day[2])) ?? "[]")
            }
        }
        self.init(
            phone: rest.phone, macs: rest.macs, samples: rest.samples, usage: try read(days),
            sessions: try read(object?["sessions"] as? [[Any]] ?? []), next: rest.next)
    }
}

extension HubArchive.Reading: Codable {
    init(from decoder: any Decoder) throws {
        var values = try decoder.unkeyedContainer()
        account = try values.decode(String.self)
        resource = try values.decode(String.self)
        mac = try values.decode(String.self)
        sample = Sample(
            fetchedAt: try values.decode(Int.self), used: try values.decode(Double.self), limit: try values.decode(Double.self),
            resetsAt: try values.decode(Int?.self), windowSeconds: try values.decode(Int?.self), plan: try values.decode(String?.self))
        guard values.isAtEnd else { throw DecodingError.dataCorruptedError(in: values, debugDescription: "more than 9 values") }
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.unkeyedContainer()
        try values.encode(account)
        try values.encode(resource)
        try values.encode(mac)
        try values.encode(sample.fetchedAt)
        try values.encode(sample.used)
        try values.encode(sample.limit)
        try values.encode(sample.resetsAt)
        try values.encode(sample.windowSeconds)
        try values.encode(sample.plan)
    }
}
