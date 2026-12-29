import CrossBarMessages
import CrossBarUsage
import Foundation

// What 1% of a limit costs now, compared with what it usually costs. The method and the table of plans come from
// agentsview's `internal/planlimits/burnrate.go` and `multipliers.go`.

/// The burn rate of one provider, as a curve over the last days. 100 is the usual.
struct BurnRate: Encodable, Equatable {
    var providerKind: String
    /// Which of the provider's limits, when it has more than one of a kind.
    var models: String?
    var from: String
    var to: String
    var points: [Point]
    var promotions: [Shown]

    struct Point: Encodable, Equatable {
        var time: String
        var percent: Double

        private enum CodingKeys: String, CodingKey { case time, percent }

        func encode(to encoder: any Encoder) throws {
            var point = encoder.container(keyedBy: CodingKeys.self)
            try point.encode(time, forKey: .time)
            try point.encodeNumber(percent, forKey: .percent)
        }
    }

    struct Shown: Encodable, Equatable {
        var start: String
        var end: String
        var factor: Int
    }

    private enum CodingKeys: String, CodingKey {
        case models, from, to, points, promotions
        case providerKind = "provider_kind"
    }
}

extension BurnRate {
    /// How many local days the typical cost looks back, today included.
    static let days = 30
    static let chart = 72 * 3600
    static let hour = 3600
    /// The time between two points of the curve.
    static let step = UsageReport.costStep
    /// The standard deviation of the weights that smooth the curve. It evens out whole percents and the minutes
    /// between a message and the reading that shows it.
    static let smoothing = 3600
    /// The same when a weekly limit is among the readings: one of its points can be hours of use.
    static let coarse = 21_600
    /// The fewest points that make a day's rate. Below it, rounding moves the rate by more than a tenth.
    static let minDay = 10.0
    /// The fewest weighted points behind a point of the curve.
    static let minCurve = 5.0
    static let minDays = 3
    /// The share of the points that recorded cost has to explain. Low, so that a real cut of a limit still shows.
    static let explained = 0.2
    /// The longest time between two readings that still counts as continuous. In a longer one a window can fill
    /// and start over unseen.
    static let gap = 2700

    /// The limits that fill together, and the cost that fills them.
    struct Meter {
        var provider: String
        var models: String?
        var session = "session"
        var weekly = "weekly"
        /// The key in `LinkMessage.costs`.
        var costs: CostKey
    }

    /// Antigravity limits Gemini and the models of others apart.
    static let meters = [
        Meter(provider: "claude", costs: .claude),
        Meter(provider: "codex", costs: .codex),
        Meter(provider: "antigravity", models: "gemini", session: "geminiSession", weekly: "geminiWeekly", costs: .antigravity),
        Meter(provider: "antigravity", models: "other", session: "nonGeminiSession", weekly: "nonGeminiWeekly", costs: .antigravityOther)
    ]

    /// A period in which a provider announced that use counts less.
    struct Promotion {
        var provider: String
        var start: Int
        var end: Int
        /// How many times as far the limits go.
        var factor: Int
    }

    static let announced = [
        // https://support.claude.com/en/articles/19096155-holiday-2026-usage-promotion
        // 2026-12-21T19:00:00Z to 2027-01-04T00:00:00Z.
        Promotion(provider: "claude", start: 1_797_879_600, end: 1_799_020_800, factor: 2)
    ]

    static func promotion(at time: Int, in promotions: [Promotion]) -> Int? {
        promotions.firstIndex { time >= $0.start && time < $0.end }
    }

    /// A plan's session and weekly limit as multiples of the provider's smallest plan. 0 means it has no such limit.
    static func multiples(provider: String, plan: String) -> (session: Double, weekly: Double)? {
        switch (provider, plan) {
        case ("claude", "Pro"): (1, 1)
        case ("claude", "Max"): (5, 5)
        case ("claude", "Ultra"): (0, 10)
        case ("claude", "Team"): (1.25, 1)
        case ("claude", "Team 5x"): (6.25, 5)
        case ("codex", "Plus"), ("codex", "Team"), ("codex", "Standard"): (1, 1)
        case ("codex", "Premium"), ("codex", "Business Premium"), ("codex", "Pro 100"): (0, 10)
        case ("codex", "Pro 200"): (0, 20)
        case ("codex", "Pro 500"): (0, 50)
        default: nil
        }
    }

    /// One account's readings while on one plan.
    struct Split {
        var session: [Sample] = []
        var weekly: [Sample] = []
    }

    /// Readings of one limit, and what one of its points counts when a provider's accounts are added up.
    struct Group {
        var samples: [Sample]
        var weight: Double
    }

    /// The readings that can be added up, and whether a weekly limit is among them. The unit is one percent of the
    /// smallest plan's session limit. An account without that limit is measured on its weekly one, converted with
    /// how many session points one weekly point was on the other accounts. Nothing when they can't be added up.
    static func groups(provider: String, splits: [(plan: String, split: Split)]) -> (groups: [Group], coarse: Bool)? {
        let same = splits.allSatisfy { $0.plan == splits.first?.plan }
        var groups: [Group] = []
        var weeklyOnly: [(split: Split, weekly: Double)] = []
        var sessionPoints = 0.0
        var weeklyPoints = 0.0
        for (plan, split) in splits {
            // Accounts on one plan need no multiples.
            guard let (session, weekly) = multiples(provider: provider, plan: plan) ?? (same ? (1, 1) : nil) else { return nil }
            if session > 0, !split.session.isEmpty {
                groups.append(Group(samples: split.session, weight: session))
                if weekly > 0, !split.weekly.isEmpty {
                    sessionPoints += session * pointsMoved(split.session)
                    weeklyPoints += weekly * pointsMoved(split.weekly)
                }
            } else if !split.weekly.isEmpty {
                weeklyOnly.append((split, weekly))
            }
        }
        let coarse = !weeklyOnly.isEmpty
        if coarse {
            let perWeekly: Double
            if groups.isEmpty {
                perWeekly = 1
            } else if weeklyPoints < minDay {
                return nil
            } else {
                perWeekly = sessionPoints / weeklyPoints
            }
            for (split, weekly) in weeklyOnly {
                if weekly == 0 { return nil }
                groups.append(Group(samples: split.weekly, weight: weekly * perWeekly))
            }
        }
        return groups.isEmpty ? nil : (groups, coarse)
    }

    /// The points used between two readings in a row.
    private static func moved(_ before: Sample, _ after: Sample) -> Double {
        Limits.wasReset(before, after) ? after.percent : Double.maximum(after.percent - before.percent, 0)
    }

    private static func pointsMoved(_ samples: [Sample]) -> Double {
        var sum = 0.0
        for (before, after) in zip(samples, samples.dropFirst()) where seconds(from: before, to: after) <= gap {
            sum += moved(before, after)
        }
        return sum
    }

    private static func seconds(from before: Sample, to after: Sample) -> Int {
        let (seconds, overflow) = after.fetchedAt.subtractingReportingOverflow(before.fetchedAt)
        return overflow ? Int.max : seconds
    }

    /// The points used in each bin of time, by the bin's start. Points between two readings are spread evenly.
    /// Bins that readings start or pause in show only part of the use and are left out.
    static func points(_ groups: [Group], length: Int, bin: (Int) -> Int) -> [Int: Double] {
        var bins: [Int: Double] = [:]
        var partial: Set<Int> = []
        for group in groups {
            func leaveOut(_ time: Int) {
                let start = bin(time)
                if start != time { partial.insert(start) }
            }
            if let first = group.samples.first { leaveOut(first.fetchedAt) }
            for (earlier, later) in zip(group.samples, group.samples.dropFirst()) {
                let (before, after) = (earlier.fetchedAt, later.fetchedAt)
                let elapsed = seconds(from: earlier, to: later)
                if elapsed > gap {
                    leaveOut(before)
                    leaveOut(after)
                    continue
                }
                let perSecond = group.weight * moved(earlier, later) / Double(elapsed)
                var from = before
                while from < after {
                    let start = bin(from)
                    let (end, overflow) = start.addingReportingOverflow(length)
                    let to = overflow ? after : min(end, after)
                    // A bin that doesn't reach past its own time would never end.
                    guard to > from else { break }
                    bins[start, default: 0] += perSecond * Double(to - from)
                    from = to
                }
            }
        }
        for start in partial { bins[start] = nil }
        return bins
    }

    /// Added-up use. Points that recorded cost doesn't explain were used somewhere CrossBar doesn't see.
    private struct Tally {
        var dollars = 0.0
        var points = 0.0
        var unrecorded = 0.0

        mutating func add(_ points: Double, _ dollars: Double, recorded: Bool) {
            if recorded {
                self.points += points
                self.dollars += dollars
            } else {
                unrecorded += points
            }
        }

        /// Dollars per point. None when most points are unrecorded, since the others are likely mixed too.
        func rate(atLeast: Double) -> Double? {
            points >= atLeast && points >= unrecorded ? dollars / points : nil
        }
    }

    /// The median of the daily rates outside promotions.
    static func typicalCost(hours: [Int: Double], costs: [Int: Double], promotions: [Promotion], zone: TimeZone) -> Double? {
        var days: [Int: Tally] = [:]
        // In order, so that the same readings always add up to the same.
        for (hour, points) in hours.sorted(by: { $0.key < $1.key }) where promotion(at: hour, in: promotions) == nil {
            let dollars = costs[hour] ?? 0
            days[Clock.day(hour, zone: zone), default: Tally()].add(points, dollars, recorded: dollars > 0)
        }
        let rates = days.values.compactMap { $0.rate(atLeast: minDay) }.sorted { !$1.isTotallyOrdered(belowOrEqualTo: $0) }
        guard rates.count >= minDays else { return nil }
        return (rates[(rates.count - 1) / 2] + rates[rates.count / 2]) / 2
    }

    /// The use of one step.
    struct Bin {
        var start: Int
        var points: Double
        var dollars: Double
        /// Whether cost around it explains its points.
        var recorded: Bool
    }

    /// The bins at most `reach` away from `at`. `bins` is in order.
    private static func around(_ bins: [Bin], at: Int, reach: Int) -> ArraySlice<Bin> {
        /// The first index whose bin doesn't come before.
        func index(_ comesBefore: (Int) -> Bool) -> Int {
            var (low, high) = (0, bins.count)
            while low < high {
                let middle = (low + high) / 2
                if comesBefore(bins[middle].start) { low = middle + 1 } else { high = middle }
            }
            return low
        }
        let (lowest, under) = at.subtractingReportingOverflow(reach)
        let (highest, over) = at.addingReportingOverflow(reach)
        let first = index { $0 < (under ? Int.min : lowest) }
        let end = index { $0 <= (over ? Int.max : highest) }
        return bins[first..<max(first, end)]
    }

    /// A reading can come just after the message it reflects, so the bins nearby count too.
    static func markRecorded(_ bins: inout [Bin], typical: Double, near: Int) {
        let recorded = bins.map { bin in
            var points = 0.0
            var dollars = 0.0
            for nearby in around(bins, at: bin.start, reach: near) {
                points += nearby.points
                dollars += nearby.dollars
            }
            return dollars > 0 && dollars / typical >= explained * points
        }
        for index in bins.indices { bins[index].recorded = recorded[index] }
    }

    /// The time and percentage around each bin that has recorded use nearby. Points and cost are added up before
    /// they are divided, the nearer the heavier, and never across the edge of a promotion.
    static func curve(_ bins: [Bin], promotions: [Promotion], typical: Double, smoothing: Int) -> [(time: Int, percent: Double)] {
        var curve: [(time: Int, percent: Double)] = []
        for at in bins {
            let promotion = promotion(at: at.start, in: promotions)
            var tally = Tally()
            var used = false
            for bin in around(bins, at: at.start, reach: 3 * smoothing) where Self.promotion(at: bin.start, in: promotions) == promotion {
                // No more than three times `smoothing`, as `around` has it.
                let away = abs(bin.start - at.start)
                let sigmas = Double(away) / Double(smoothing)
                let weight = exp(-sigmas * sigmas / 2)
                tally.add(weight * bin.points, weight * bin.dollars, recorded: bin.recorded)
                used = used || (bin.recorded && bin.points > 0 && away <= smoothing)
            }
            if let rate = tally.rate(atLeast: minCurve), used {
                let (middle, overflow) = at.start.addingReportingOverflow(step / 2)
                curve.append((overflow ? Int.max : middle, rate / typical * 100))
            }
        }
        return curve
    }

    /// The start of the step that `time` is in.
    static func stepStart(_ time: Int) -> Int {
        let remainder = time % step
        let (start, overflow) = time.subtractingReportingOverflow(remainder < 0 ? remainder + step : remainder)
        return overflow ? Int.min : start
    }
}

extension Database {
    /// The rate of every meter that has enough readings and cost to tell. `plans` are the accounts' current ones,
    /// by account key.
    func burnRates(costs: [String: [LinkCost]], plans: [String: String], now: Int, zone: TimeZone) throws -> [BurnRate] {
        let since = Clock.local(day: Clock.day(now, zone: zone), adding: 1 - BurnRate.days, hour: 0, zone: zone)
        let (next, overflow) = Clock.hour(now, zone: zone).addingReportingOverflow(BurnRate.hour)
        let to = overflow ? Int.max : next
        let (start, underflow) = to.subtractingReportingOverflow(BurnRate.chart)
        let from = underflow ? Int.min : start
        func text(_ time: Int) -> String { Clock.localText(time, zone: zone) }
        var rates: [BurnRate] = []
        for meter in BurnRate.meters {
            let provider = meter.provider
            guard let costs = costs[meter.costs.rawValue], !costs.isEmpty else { continue }
            let splits = try splits(meter, plans: plans, since: since, now: now)
            guard let (groups, coarse) = BurnRate.groups(provider: provider, splits: splits) else { continue }
            let promotions = BurnRate.announced.filter { $0.provider == provider }
            let hours = BurnRate.points(groups, length: BurnRate.hour) { Clock.hour($0, zone: zone) }
            var hourly: [Int: Double] = [:]
            for cost in costs { hourly[Clock.hour(cost.start, zone: zone), default: 0] += cost.dollars }
            guard let typical = BurnRate.typicalCost(hours: hours, costs: hourly, promotions: promotions, zone: zone) else { continue }

            let steps = Dictionary(costs.map { ($0.start, $0.dollars) }, uniquingKeysWith: { _, later in later })
            let first = BurnRate.stepStart(from)
            var bins = BurnRate.points(groups, length: BurnRate.step, bin: BurnRate.stepStart)
                .filter { $0.key >= first }
                .sorted { $0.key < $1.key }
                .map { BurnRate.Bin(start: $0.key, points: $0.value, dollars: steps[$0.key] ?? 0, recorded: false) }
            let (near, smoothing) = coarse ? (BurnRate.coarse, BurnRate.coarse) : (BurnRate.step, BurnRate.smoothing)
            BurnRate.markRecorded(&bins, typical: typical, near: near)
            // Cost can still arrive for the latest use and would make its rate look low.
            bins.removeSubrange((bins.lastIndex { $0.dollars > 0 } ?? 0)...)
            let curve = BurnRate.curve(bins, promotions: promotions, typical: typical, smoothing: smoothing)
            if curve.isEmpty { continue }
            rates.append(BurnRate(
                providerKind: provider,
                models: meter.models,
                from: text(from),
                to: text(to),
                points: curve.map { BurnRate.Point(time: text($0.time), percent: $0.percent) },
                promotions: promotions.filter { $0.start < to && $0.end > from }.map {
                    BurnRate.Shown(start: text($0.start), end: text($0.end), factor: $0.factor)
                }))
        }
        return rates
    }

    /// A meter's readings by account and plan, with the plan's name, in the order of both.
    private func splits(_ meter: BurnRate.Meter, plans: [String: String], since: Int, now: Int) throws -> [(plan: String, split: BurnRate.Split)] {
        struct Key: Hashable, Comparable {
            var account: String
            var plan: String

            /// By bytes, as the database orders them.
            static func < (left: Key, right: Key) -> Bool {
                if left.account.utf8.elementsEqual(right.account.utf8) { return left.plan.utf8.lexicographicallyPrecedes(right.plan.utf8) }
                return left.account.utf8.lexicographicallyPrecedes(right.account.utf8)
            }
        }
        var splits: [Key: BurnRate.Split] = [:]
        for resource in [meter.session, meter.weekly] {
            for account in try accounts(resource: resource) where AccountKey(rawValue: account).provider == meter.provider {
                for sample in try samples(account: account, resource: resource, from: since, to: now) {
                    let plan = sample.plan.flatMap { $0.isEmpty ? nil : $0 } ?? plans[account] ?? ""
                    let key = Key(account: account, plan: plan)
                    if resource == meter.session {
                        splits[key, default: BurnRate.Split()].session.append(sample)
                    } else {
                        splits[key, default: BurnRate.Split()].weekly.append(sample)
                    }
                }
            }
        }
        return splits.sorted { $0.key < $1.key }.map { (plan: $0.key.plan, split: $0.value) }
    }
}
