import CrossBarMessages
import Foundation

/// What a limit's readings show: today's use and the history chart.
enum Limits {
    /// Windows of six days or more count as weekly.
    static let longWindow = 518_400
    /// A reading older than this at midnight says too little about where the day started.
    fileprivate static let beforeMidnight = 12 * 3600
    /// Reset times of one window differ by a few seconds from reading to reading.
    private static let sameReset = 300
    /// The fewest points that use falls by when a provider resets a limit ahead of time.
    private static let earlyReset = 5.0

    /// Whether the window started over between two readings in a row. A provider can also reset a limit ahead of
    /// time and keep its reset time: use then falls by half or more. A smaller fall is a correction, and with
    /// another plan the same use is another percentage.
    static func wasReset(_ before: Sample, _ after: Sample) -> Bool {
        guard let resetsBefore = before.resetsAt, let resetsAfter = after.resetsAt else { return after.percent < before.percent }
        let (from, to) = (before.percent, after.percent)
        let samePlan = before.plan == nil || after.plan == nil || before.plan == after.plan
        return later(resetsAfter, than: resetsBefore) > sameReset || (samePlan && from - to >= earlyReset && to <= from / 2)
    }

    /// `after - before`, held within what a number can be.
    private static func later(_ after: Int, than before: Int) -> Int {
        let (difference, overflow) = after.subtractingReportingOverflow(before)
        return overflow ? (after < before ? Int.min : Int.max) : difference
    }

    /// The points used since `midnight`, or nothing when the readings don't tell.
    static func delta(_ samples: [Sample], midnight: Int) -> Int? {
        let today = samples[(samples.lastIndex { $0.fetchedAt <= midnight } ?? 0)...]
        guard today.count > 1, let first = today.first, let last = today.last else { return nil }
        var base = first.percent
        for (before, after) in zip(today, today.dropFirst()) where wasReset(before, after) {
            base = 0
        }
        let points = Double.maximum(last.percent - base, 0).rounded()
        return points < Double(Int.max) ? Int(points) : Int.max
    }

    /// Half days for a weekly limit, hours for the others, in order.
    fileprivate static func slotBounds(window: Int, now: Int, zone: TimeZone) -> [(start: Int, end: Int)] {
        if window < longWindow {
            let last = Clock.hour(now, zone: zone)
            return (0..<48).reversed().map { back in
                let start = saturating(last, minus: back * 3600)
                return (start, saturating(start, minus: -3600))
            }
        }
        let today = Clock.day(now, zone: zone)
        let bounds = (-27...1).flatMap { day in
            [0, 12].map { Clock.local(day: today, adding: day, hour: $0, zone: zone) }
        }
        return zip(bounds, bounds.dropFirst()).map { (start: $0, end: $1) }.filter { $0.start <= now }
    }

    fileprivate static func saturating(_ time: Int, minus seconds: Int) -> Int { later(time, than: seconds) }
}

/// What the history chart of one limit shows.
struct LimitHistory: Encodable, Equatable {
    var windowSeconds = 0
    /// Tokens and cost beside the percentages are not there yet.
    var usage = "unsupported"
    var slots: [Slot] = []
    var windows: [Window] = []

    struct Slot: Encodable, Equatable {
        var start: String
        var end: String
        var percent: Double?

        private enum CodingKeys: String, CodingKey { case start, end, percent }

        func encode(to encoder: any Encoder) throws {
            var slot = encoder.container(keyedBy: CodingKeys.self)
            try slot.encode(start, forKey: .start)
            try slot.encode(end, forKey: .end)
            if let percent { try slot.encodeNumber(percent, forKey: .percent) }
        }
    }

    struct Window: Encodable, Equatable {
        var start: String?
        var resetsAt: String?
        var readAt: String
        var percent: Double
        var current: Bool

        private enum CodingKeys: String, CodingKey {
            case start, percent, current
            case resetsAt = "resets_at"
            case readAt = "read_at"
        }

        func encode(to encoder: any Encoder) throws {
            var window = encoder.container(keyedBy: CodingKeys.self)
            try window.encodeIfPresent(start, forKey: .start)
            try window.encodeIfPresent(resetsAt, forKey: .resetsAt)
            try window.encode(readAt, forKey: .readAt)
            try window.encodeNumber(percent, forKey: .percent)
            try window.encode(current, forKey: .current)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case usage, slots, windows
        case windowSeconds = "window_seconds"
    }
}

extension KeyedEncodingContainer {
    /// Null for what JSON can't say, which absurd readings can add up to.
    mutating func encodeNumber(_ number: Double, forKey key: Key) throws {
        if number.isFinite { try encode(number, forKey: key) } else { try encodeNil(forKey: key) }
    }
}

extension Sample {
    /// In this order whole percentages stay whole.
    var percent: Double { used * 100 / limit }
}

extension LimitResource {
    /// `windowSeconds` as whole seconds, if it is a real one.
    var window: Int? {
        guard let windowSeconds, windowSeconds >= 1, windowSeconds < Double(Clock.endOfTime) else { return nil }
        return Int(windowSeconds)
    }
}

extension Database {
    /// Stores a reading of every limit with a percentage.
    func record(_ accounts: [LinkAccount], mac: String) throws {
        try connection.transaction {
            for account in accounts {
                guard let fetchedAt = account.fetchedAt, (0..<Clock.endOfTime).contains(fetchedAt) else { continue }
                for (name, resource) in account.resources {
                    guard resource.kind == "consumption", let used = resource.used, let limit = resource.limit,
                          used.isFinite, limit.isFinite, limit > 0
                    else { continue }
                    let sample = Sample(
                        fetchedAt: fetchedAt, used: used, limit: limit, resetsAt: resource.resetsAt.flatMap(Clock.parse),
                        windowSeconds: resource.window, plan: account.plan)
                    // The app can correct the plan of a reading later.
                    try store(account: account.key.rawValue, resource: name, mac: mac, sample, onConflict: .update)
                }
            }
        }
    }

    /// The points used since local midnight.
    func todayDelta(account: String, resource: String, now: Int, zone: TimeZone) throws -> Int? {
        let midnight = Clock.midnight(now, zone: zone)
        let from = Limits.saturating(midnight, minus: Limits.beforeMidnight)
        return Limits.delta(try samples(account: account, resource: resource, from: from, to: now), midnight: midnight)
    }

    func history(account: String, resource: String, now: Int, zone: TimeZone) throws -> LimitHistory {
        guard let window = try windowSeconds(account: account, resource: resource, now: now) else { return LimitHistory() }
        let bounds = Limits.slotBounds(window: window, now: now, zone: zone)
        guard let first = bounds.first?.start else { return LimitHistory(windowSeconds: window) }
        // Far enough back to see where the first window shown started.
        let from = Limits.saturating(Limits.saturating(first, minus: window), minus: 86_400)
        let samples = try samples(account: account, resource: resource, from: from, to: now)
        func text(_ time: Int) -> String { Clock.localText(time, zone: zone) }

        var read = 0
        let slots = bounds.map { start, end in
            // The bounds are in order, so the readings before the end only grow.
            while read < samples.count, samples[read].fetchedAt < end { read += 1 }
            let last = read > 0 && samples[read - 1].fetchedAt >= start ? samples[read - 1] : nil
            return LimitHistory.Slot(start: text(start), end: text(end), percent: last?.percent)
        }

        // An idle window's reset time slides, so a split needs use before it.
        var groups: [[Sample]] = []
        for sample in samples {
            if let before = groups.last?.last, before.percent == 0 || !Limits.wasReset(before, sample) {
                groups[groups.count - 1].append(sample)
            } else {
                groups.append([sample])
            }
        }
        var windows: [LimitHistory.Window] = []
        for (index, group) in groups.enumerated() {
            guard let last = group.last, last.fetchedAt >= first else { continue }
            let scheduled = window > 0 ? last.resetsAt.map { Limits.saturating($0, minus: window) } : nil
            // It started after the last reading of the window before, also when its reset time is unknown.
            let before = index > 0 ? groups[index - 1].last?.fetchedAt : nil
            let start = [scheduled, before].compactMap(\.self).max()
            windows.append(LimitHistory.Window(
                start: start.map(text), resetsAt: last.resetsAt.map(text), readAt: text(last.fetchedAt), percent: last.percent,
                current: index == groups.count - 1 && last.resetsAt.map { now < $0 } ?? true))
        }
        return LimitHistory(windowSeconds: window, slots: slots, windows: windows)
    }
}
