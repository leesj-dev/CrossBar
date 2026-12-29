import Foundation

/// What one session used with one model in a quarter of an hour: the unit in which Macs tell each other their usage.
/// Quarters fit the hours of every time zone.
public struct UsagePart: Equatable, Sendable {
    /// How long a part is, in seconds.
    public static let length = 900
    /// Ends a day before the year 10000, which some time zones reach earlier and a day's text has no room for.
    static let validStart = 1..<253_402_214_400
    static let validCount = 0...10_000_000_000

    public struct Amount: Equatable, Sendable {
        public var requests = 0
        public var tokens = TokenCounts.zero
        /// USD of the priced requests.
        public var cost = 0.0
        public var pricedRequests = 0
        public var pricedTokens = 0

        public init() {}

        mutating func add(tokens: TokenCounts, cost price: Double?) {
            requests += 1
            self.tokens += tokens
            guard let price else { return }
            cost += price
            pricedRequests += 1
            pricedTokens += tokens.total
        }

        mutating func add(_ more: Amount) {
            requests += more.requests
            tokens += more.tokens
            cost += more.cost
            pricedRequests += more.pricedRequests
            pricedTokens += more.pricedTokens
        }

        static func - (lhs: Amount, rhs: Amount) -> Amount {
            var rest = lhs
            rest.requests -= rhs.requests
            rest.tokens.input -= rhs.tokens.input
            rest.tokens.output -= rhs.tokens.output
            rest.tokens.cacheRead -= rhs.tokens.cacheRead
            rest.tokens.cacheWrite -= rhs.tokens.cacheWrite
            rest.cost -= rhs.cost
            rest.pricedRequests -= rhs.pricedRequests
            rest.pricedTokens -= rhs.pricedTokens
            return rest
        }
    }

    /// Epoch seconds.
    public var start: Int
    public var harness: Harness
    /// As the engine reports it.
    public var model: String
    /// `harness:id`, or empty when the usage belongs to no known session.
    public var session: String
    public var amount: Amount
    /// Only subagents of the session used it, so its model is not the session's. Known for Codex only.
    public var isSubagent: Bool

    public init(start: Int, harness: Harness, model: String, session: String, amount: Amount = Amount(), isSubagent: Bool = false) {
        self.start = start
        self.harness = harness
        self.model = model
        self.session = session
        self.amount = amount
        self.isSubagent = isSubagent
    }

    /// What makes two parts the same, on whichever Mac they are.
    struct Identity: Hashable {
        var start: Int
        var harness: Harness
        var model, session: String
    }

    private mutating func add(_ other: UsagePart) {
        amount.add(other.amount)
        isSubagent = isSubagent && other.isSubagent
    }

    var identity: Identity { Identity(start: start, harness: harness, model: model, session: session) }

    /// The parts of each UTC day, counted since 1970, always in the same order and with costs that don't depend on
    /// the order of adding.
    static func byDay(_ parts: [UsagePart]) -> [Int: [UsagePart]] {
        // The logs can have several names for one session.
        var merged: [Identity: UsagePart] = [:]
        for part in parts {
            merged[part.identity, default: UsagePart(
                start: part.start, harness: part.harness, model: part.model, session: part.session, isSubagent: part.isSubagent)
            ].add(part)
        }
        let rounded = merged.values.map { part in
            var part = part
            part.amount.cost = (part.amount.cost * 1e8).rounded() / 1e8
            return part
        }
        return Dictionary(grouping: rounded) { Int((Double($0.start) / 86_400).rounded(.down)) }.mapValues { day in
            day.sorted { ($0.start, $0.harness.rawValue, $0.model, $0.session) < ($1.start, $1.harness.rawValue, $1.model, $1.session) }
        }
    }
}

extension UsagePart: Codable {
    public init(from decoder: any Decoder) throws {
        var values = try decoder.unkeyedContainer()
        start = try values.decode(Int.self)
        harness = try values.decode(Harness.self)
        model = try values.decode(String.self)
        session = try values.decode(String.self)
        amount = Amount()
        amount.requests = try values.decode(Int.self)
        amount.tokens.input = try values.decode(Int.self)
        amount.tokens.output = try values.decode(Int.self)
        amount.tokens.cacheRead = try values.decode(Int.self)
        amount.tokens.cacheWrite = try values.decode(Int.self)
        amount.cost = try values.decode(Double.self)
        amount.pricedRequests = try values.decode(Int.self)
        amount.pricedTokens = try values.decode(Int.self)
        // An earlier version doesn't send it, and a later one can send something else.
        isSubagent = (try? values.decode(Bool.self)) ?? false
        let tokens = amount.tokens
        let counts = [amount.requests, tokens.input, tokens.output, tokens.cacheRead, tokens.cacheWrite,
                      amount.pricedRequests, amount.pricedTokens]
        guard Self.validStart.contains(start), counts.allSatisfy(Self.validCount.contains) else {
            throw DecodingError.dataCorruptedError(in: values, debugDescription: "Usage time or count out of range")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.unkeyedContainer()
        try values.encode(start)
        try values.encode(harness)
        try values.encode(model)
        try values.encode(session)
        for number in [amount.requests, amount.tokens.input, amount.tokens.output, amount.tokens.cacheRead, amount.tokens.cacheWrite] {
            try values.encode(number)
        }
        try values.encode(amount.cost)
        try values.encode(amount.pricedRequests)
        try values.encode(amount.pricedTokens)
        if isSubagent { try values.encode(true) }
    }
}

/// Adds up the usage of several Macs. Of a session that more than one has, as after copying the logs, each part counts
/// once: the one with the most tokens, as a whole.
public struct UsageOnce {
    private var known: [UsagePart.Identity: UsagePart.Amount] = [:]

    public init() {}

    /// What this part adds to those before it, or nil for nothing.
    public mutating func add(_ part: UsagePart) -> UsagePart.Amount? {
        // Without a session nobody knows whether they are the same.
        guard !part.session.isEmpty else { return part.amount }
        let before = known[part.identity]
        if let before, part.amount.tokens.total <= before.tokens.total { return nil }
        known[part.identity] = part.amount
        return before.map { part.amount - $0 } ?? part.amount
    }
}

extension UsageReport {
    /// This report with the usage of other Macs, in the same time zone, each part once. `ownParts` is what this report
    /// holds, in parts.
    public func adding(_ macs: [[Int: [UsagePart]]], ownParts: [Int: [UsagePart]]) -> UsageReport {
        let zone = TimeZone(identifier: timeZone) ?? .current
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var hours: [Int: (start: Date, day: UsageDay)] = [:]
        var once = UsageOnce()
        var latest: [String: (start: Int, local: Bool)] = [:]
        for part in ownParts.values.joined() where !part.session.isEmpty {
            _ = once.add(part)
            if part.isSubagent { continue }
            latest[part.session] = (max(part.start, latest[part.session]?.start ?? .min), true)
        }
        var added = Dictionary(uniqueKeysWithValues: rows.map {
            (UsageRow.Key(harness: $0.harness, model: $0.model, hourStart: $0.hourStart), $0)
        })
        var report = self
        for part in macs.lazy.flatMap(\.values).joined() {
            guard let more = once.add(part) else { continue }
            let hour = hours[part.start] ?? {
                let date = Date(timeIntervalSince1970: TimeInterval(part.start))
                let start = calendar.dateInterval(of: .hour, for: date)?.start ?? date
                return (start, UsageDay(date: start, timeZone: zone))
            }()
            hours[part.start] = hour
            added[UsageRow.Key(harness: part.harness, model: part.model, hourStart: hour.start), default: UsageRow(
                harness: part.harness, model: part.model, hourStart: hour.start, date: hour.day, requests: 0, tokens: .zero)
            ].add(more, session: part.session)
            if !part.session.isEmpty {
                var usage = (report.sessions[part.session] ?? SessionUsage()).merging(SessionUsage(
                    requests: more.requests, tokens: more.tokens, cost: more.cost, pricedRequests: more.pricedRequests,
                    lastModel: part.isSubagent ? nil : part.model))
                // Only this Mac knows the exact order within a quarter. Break remote ties by model name.
                let previous = latest[part.session] ?? (.min, false)
                if !part.isSubagent, part.start > previous.start ||
                    (part.start == previous.start && !previous.local && part.model > (usage.lastModel ?? "")) {
                    usage.lastModel = part.model
                    latest[part.session] = (part.start, false)
                }
                report.sessions[part.session] = usage
            }
        }
        report.rows = added.values.sorted {
            ($0.hourStart, $0.harness.rawValue, $0.model) < ($1.hourStart, $1.harness.rawValue, $1.model)
        }
        return report
    }
}

extension UsageRow {
    fileprivate mutating func add(_ more: UsagePart.Amount, session: String) {
        requests += more.requests
        tokens += more.tokens
        cost += more.cost
        pricedRequests += more.pricedRequests
        pricedTokens += more.pricedTokens
        if !session.isEmpty { sessionKeys.insert(session) }
    }
}
