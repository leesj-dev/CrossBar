import AppKit
import CrossBarAccounts
import Foundation

/// Exit codes of the command line tool, as its help lists them.
enum ExitCode {
    static let printed: Int32 = 0
    static let badArguments: Int32 = 2
    static let nothingFetched: Int32 = 4
    static let appNotRunning: Int32 = 5
    static let timedOut: Int32 = 6
    /// An account change was refused or failed.
    static let changeFailed: Int32 = 7
}

protocol RefreshClock: Sendable {
    func now() -> Date
    func sleep(seconds: TimeInterval) async
}

struct SystemRefreshClock: RefreshClock {
    func now() -> Date { Date() }
    func sleep(seconds: TimeInterval) async { try? await Task.sleep(for: .seconds(seconds)) }
}

/// When the app last fetched each account, as it saved it. Accounts with no reading are left out.
@MainActor
protocol RefreshSnapshotSource: AnyObject {
    func fetchedAt(accountIDs: [String]) -> [String: Date]
}

/// What the app has said about one request so far.
enum RefreshReply: Equatable, Sendable {
    case none
    case accepted
    case finished
}

/// The line to the running app: whether it runs, the request, and its replies.
@MainActor
protocol RefreshChannel: AnyObject {
    var isAppRunning: Bool { get }
    var reply: RefreshReply { get }
    func send(accountIDs: [String])
}

/// Asks the app to refresh and waits until every account has a reading newer than the request, the app ends
/// its refresh without one, or the timeout passes. It holds no credentials and calls no provider.
struct RefreshWait: Sendable {
    enum Outcome: Equatable, Sendable {
        /// Every account has a reading from after the request.
        case refreshed
        /// No app runs, or none answered the request in time.
        case appNotRunning
        /// The app ended its refresh, but some account has no new reading: its read failed or is held off.
        case notAllRefreshed
        case timedOut
    }

    var timeout: TimeInterval
    /// How long a running app gets to say it took the request.
    var answerTimeout: TimeInterval = 5
    /// After the app says it finished, how long its saved reading gets to reach this process.
    var finishGrace: TimeInterval = 2
    var pollInterval: TimeInterval = 0.25

    /// The app saves when it fetched to the whole second, so a reading counts from the start of the second
    /// the request was made in.
    static func isFresh(_ fetchedAt: Date, since startedAt: Date) -> Bool {
        fetchedAt >= Date(timeIntervalSinceReferenceDate: startedAt.timeIntervalSinceReferenceDate.rounded(.down))
    }

    @MainActor
    func run(
        accountIDs: [String],
        startedAt: Date,
        clock: any RefreshClock,
        source: any RefreshSnapshotSource,
        channel: any RefreshChannel
    ) async -> Outcome {
        guard channel.isAppRunning else { return .appNotRunning }
        let deadline = startedAt.addingTimeInterval(timeout)
        let answerDeadline = startedAt.addingTimeInterval(min(answerTimeout, timeout))
        channel.send(accountIDs: accountIDs)
        var finishedSeenAt: Date?
        while true {
            let fetched = source.fetchedAt(accountIDs: accountIDs)
            if accountIDs.allSatisfy({ fetched[$0].map { Self.isFresh($0, since: startedAt) } ?? false }) {
                return .refreshed
            }
            let now = clock.now()
            switch channel.reply {
            case .none:
                if now >= answerDeadline { return .appNotRunning }
            case .accepted:
                break
            case .finished:
                let seenAt = finishedSeenAt ?? now
                finishedSeenAt = seenAt
                if now >= seenAt.addingTimeInterval(finishGrace) { return .notAllRefreshed }
            }
            if now >= deadline { return .timedOut }
            await clock.sleep(seconds: max(0, min(pollInterval, deadline.timeIntervalSince(now))))
        }
    }
}

/// Reads the app's saved readings from its settings domain, rereading them from disk each time.
@MainActor
final class DefaultsSnapshotSource: RefreshSnapshotSource {
    private let defaults: UserDefaults
    private let bundleIdentifier: String

    init(defaults: UserDefaults, bundleIdentifier: String) {
        self.defaults = defaults
        self.bundleIdentifier = bundleIdentifier
    }

    func fetchedAt(accountIDs: [String]) -> [String: Date] {
        CFPreferencesAppSynchronize(bundleIdentifier as CFString)
        return UsageReader.fetchedAt(defaults, accountIDs: accountIDs)
    }
}

/// Talks to the app through distributed notifications named after its bundle identifier.
@MainActor
final class DistributedRefreshChannel: RefreshChannel {
    private let bundleIdentifier: String
    private let center: DistributedNotificationCenter
    private let requestID = UUID().uuidString
    private var observer: (any NSObjectProtocol)?
    private(set) var reply: RefreshReply = .none

    init(bundleIdentifier: String, center: DistributedNotificationCenter = .default()) {
        self.bundleIdentifier = bundleIdentifier
        self.center = center
    }

    var isAppRunning: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).contains { !$0.isTerminated }
    }

    func send(accountIDs: [String]) {
        if observer == nil {
            observer = center.addObserver(
                forName: LimitsRefreshSignal.replyName(bundleIdentifier: bundleIdentifier),
                object: requestID,
                queue: .main
            ) { [weak self] notification in
                let state = (notification.userInfo?[LimitsRefreshSignal.stateKey] as? String)
                    .flatMap(LimitsRefreshSignal.State.init(rawValue:))
                MainActor.assumeIsolated { self?.record(state) }
            }
        }
        center.postNotificationName(
            LimitsRefreshSignal.requestName(bundleIdentifier: bundleIdentifier),
            object: requestID,
            userInfo: [LimitsRefreshSignal.accountIDsKey: accountIDs],
            deliverImmediately: true
        )
    }

    private func record(_ state: LimitsRefreshSignal.State?) {
        switch state {
        case .accepted?: if reply == .none { reply = .accepted }
        case .finished?: reply = .finished
        case nil: break
        }
    }

    isolated deinit {
        if let observer { center.removeObserver(observer) }
    }
}

@MainActor
enum RefreshCommand {
    struct Output {
        var data: Data
        var code: Int32
        var message: String?
    }

    static func run(
        provider: String?,
        timeout: TimeInterval,
        defaults: UserDefaults,
        clock: any RefreshClock,
        source: any RefreshSnapshotSource,
        channel: any RefreshChannel
    ) async throws -> Output {
        let accountIDs = try UsageReader.accountIDs(in: defaults, token: provider)
        guard !accountIDs.isEmpty else {
            return Output(data: UsageReader.read(defaults, accountIDs: []).data, code: ExitCode.nothingFetched,
                          message: "no accounts to refresh; open CrossBar and add or enable one")
        }
        let startedAt = clock.now()
        let outcome = await RefreshWait(timeout: timeout)
            .run(accountIDs: accountIDs, startedAt: startedAt, clock: clock, source: source, channel: channel)
        let result = UsageReader.read(defaults, accountIDs: accountIDs)
        let output = { (code: Int32, message: String?) in Output(data: result.data, code: code, message: message) }
        switch outcome {
        case .appNotRunning:
            return output(ExitCode.appNotRunning, "CrossBar is not running, or this copy of it can't take refresh requests; printed the last reading")
        case .refreshed:
            return result.hasSnapshots ? output(ExitCode.printed, nil) : output(ExitCode.nothingFetched, "nothing fetched")
        case .notAllRefreshed, .timedOut:
            guard result.hasSnapshots else { return output(ExitCode.nothingFetched, "nothing fetched; see CrossBar for the error") }
            let stale = staleAccounts(accountIDs, source: source, since: startedAt)
            let reason = outcome == .timedOut
                ? "timed out after \(formatted(timeout))s"
                : "CrossBar finished refreshing without a new reading"
            return output(ExitCode.timedOut, "\(reason) for \(stale.joined(separator: ", ")); printed the last reading")
        }
    }

    private static func staleAccounts(_ ids: [String], source: any RefreshSnapshotSource, since: Date) -> [String] {
        let fetched = source.fetchedAt(accountIDs: ids)
        let stale = ids.filter { fetched[$0].map { !RefreshWait.isFresh($0, since: since) } ?? true }
        return stale.isEmpty ? ids : stale
    }

    private static func formatted(_ seconds: TimeInterval) -> String {
        seconds == seconds.rounded() ? String(Int(seconds)) : String(seconds)
    }
}
