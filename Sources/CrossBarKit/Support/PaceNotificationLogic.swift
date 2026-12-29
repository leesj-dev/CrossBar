import CrossBarAccounts
import Foundation

enum PaceMilestone: String, CaseIterable, Hashable, Sendable {
    /// These keep their old raw values, so a saved switch stays on or off through the renames.
    case critical = "underTenPercent"
    case warning = "healthyToClose"
    case burningFast = "closeToRunningOut"
    case useItOrLoseIt
}

extension PaceMilestone {
    var settingKey: String { "crossbar.notifications.\(rawValue)" }

    /// The two levels follow what's left, the same rule as the meter's color. Only this one follows the pace.
    var isPace: Bool { self == .burningFast }

    var isLevel: Bool { self == .critical || self == .warning }

    var notificationTitle: String {
        switch self {
        case .critical: "Critical"
        case .warning: "Warning"
        case .burningFast: "Burning Fast"
        case .useItOrLoseIt: "Use It or Lose It"
        }
    }

    func body(_ limits: PriorityLimits) -> String {
        switch self {
        case .critical: "\(limits.critical)% or less left for this window."
        case .warning: "\(limits.warning)% or less left for this window."
        case .burningFast: "May run out before the limit resets."
        case .useItOrLoseIt: "Over 50% left, resets in under 24 hours."
        }
    }
}

enum PaceBucket: Int, Comparable, Hashable, Sendable {
    case untracked = -1
    case healthy
    case close
    case runningOut

    static func < (lhs: PaceBucket, rhs: PaceBucket) -> Bool { lhs.rawValue < rhs.rawValue }
}

struct NotificationState: Equatable, Sendable {
    var resetsAt: Date?
    var firedMilestones: Set<PaceMilestone> = []
    var previousBucket: PaceBucket = .untracked
    var previousSeverity: MetricReading.MeterSeverity = .normal
    var primed: Bool = false
}

enum PaceNotificationLogic {
    struct Transition: Equatable {
        var fire: [PaceMilestone]
        var newState: NotificationState
    }

    static func bucket(for state: MetricReading.MeterState) -> PaceBucket {
        switch state {
        case .noData, .unpaced: .untracked
        case .healthy: .healthy
        case .closeToLimit: .close
        case .runningOut, .spent: .runningOut
        }
    }

    static func transitions(
        state: MetricReading.MeterState,
        severity: MetricReading.MeterSeverity,
        resetsAt: Date?,
        unusedNearReset: Bool,
        previous: NotificationState,
        now: Date
    ) -> Transition {
        var next = carriedOver(previous, resetsAt: resetsAt, now: now)
        let currentBucket = bucket(for: state)

        if state == .noData {
            return Transition(fire: [], newState: next)
        }

        if !next.primed {
            next.primed = true
            next.previousBucket = currentBucket
            next.previousSeverity = severity
            next.firedMilestones = unusedNearReset ? [.useItOrLoseIt] : []
            return Transition(fire: [], newState: next)
        }

        var fire: [PaceMilestone] = []
        func candidate(_ milestone: PaceMilestone) {
            if !next.firedMilestones.contains(milestone) { fire.append(milestone) }
        }

        if currentBucket != .untracked {
            let previousBucket = next.previousBucket
            if currentBucket >= .runningOut, previousBucket < .runningOut { candidate(.burningFast) }
            // Re-arms only once the pace eases to 90% of the limit, where the menu bar stops listing it as burning fast.
            if currentBucket == .healthy { next.firedMilestones.remove(.burningFast) }
            next.previousBucket = currentBucket
        }

        if severity == .critical, next.previousSeverity != .critical { candidate(.critical) }
        if severity != .normal, next.previousSeverity == .normal { candidate(.warning) }
        if severity != .critical { next.firedMilestones.remove(.critical) }
        if severity == .normal { next.firedMilestones.remove(.warning) }
        next.previousSeverity = severity

        if unusedNearReset { candidate(.useItOrLoseIt) }

        return Transition(fire: fire, newState: next)
    }

    static func carriedOver(_ previous: NotificationState, resetsAt: Date?, now: Date) -> NotificationState {
        var next = previous
        if resetWindowAdvanced(resetsAt: resetsAt, previousReset: previous.resetsAt, now: now) {
            next.firedMilestones = []
            next.previousSeverity = .normal
            next.previousBucket = .untracked
        }
        next.resetsAt = resetsAt ?? previous.resetsAt
        return next
    }

    static let useItOrLoseItLead: TimeInterval = 24 * 60 * 60

    /// Only for windows longer than a day, from the provider's own reset and what's left. A session never qualifies,
    /// and neither does a dollar limit: those are spending caps, where nothing is lost at the reset.
    static func isUnusedNearReset(_ data: MetricReading, now: Date) -> Bool {
        guard data.hasData, data.kind != .dollars, let resetsAt = data.resetsAt,
              let periodDurationMs = data.periodDurationMs, periodDurationMs > MetricPeriod.dayMs else { return false }
        let untilReset = resetsAt.timeIntervalSince(now)
        return untilReset > 0 && untilReset <= useItOrLoseItLead && Int((data.remainingFraction * 100).rounded()) > 50
    }

    static let resetWindowJitterTolerance: TimeInterval = 1

    /// A new window starts only once the old reset has passed. A reset that moves forward before then is the
    /// same window.
    static func resetWindowAdvanced(resetsAt: Date?, previousReset: Date?, now: Date) -> Bool {
        guard let resetsAt else { return false }
        guard let previousReset else { return true }
        return previousReset <= now && resetsAt.timeIntervalSince(previousReset) > resetWindowJitterTolerance
    }
}
