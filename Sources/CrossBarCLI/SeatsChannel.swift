import AppKit
import CrossBarAccounts
import CrossBarSeats
import Foundation

/// The line to the running app for `crossbar accounts` and `crossbar switch`.
@MainActor
protocol SeatsChannel: AnyObject {
    var isAppRunning: Bool { get }
    /// What the app has said about the request so far.
    var answer: SeatsSignal.Answer? { get }
    func send(_ request: SeatsRequest, at time: Date)
}

/// Asks the app and waits for its answer. This process never opens a sign-in itself: macOS lets only the app
/// read the saved ones.
struct SeatsWait: Sendable {
    enum Outcome: Equatable, Sendable {
        case answered(SeatsReply)
        /// No app runs, or none took the request in time. The app ignores a request that reaches it later.
        case appNotRunning
        /// The app took the request but has not finished. It goes on without this process.
        case timedOut
    }

    /// Reading takes a moment. AgentsView gives a read 20 seconds in all.
    static let read = SeatsWait(timeout: 12)
    /// A Claude app that doesn't load the account is quit and put back, which can take over two minutes.
    static let change = SeatsWait(timeout: 180)
    /// AgentsView stops `crossbar switch` after two minutes, so the command has to answer before that.
    static let compatibleChange = SeatsWait(timeout: 105)

    var timeout: TimeInterval
    var pollInterval: TimeInterval = 0.1

    @MainActor
    func run(_ request: SeatsRequest, clock: any RefreshClock, channel: any SeatsChannel) async -> Outcome {
        guard channel.isAppRunning else { return .appNotRunning }
        let startedAt = clock.now()
        channel.send(request, at: startedAt)
        while true {
            let waited = clock.now().timeIntervalSince(startedAt)
            switch channel.answer {
            case .finished(let reply): return .answered(reply)
            case .accepted: if waited >= timeout { return .timedOut }
            // A second longer than the app may act on the request, so its answer is never missed.
            case nil: if waited >= SeatsSignal.answerTimeout + 1 { return .appNotRunning }
            }
            await clock.sleep(seconds: pollInterval)
        }
    }
}

/// Talks to the app through distributed notifications named after its bundle identifier.
@MainActor
final class DistributedSeatsChannel: SeatsChannel {
    private let bundleIdentifier: String
    private let center: DistributedNotificationCenter
    private var requestID = ""
    private var observer: (any NSObjectProtocol)?
    private(set) var answer: SeatsSignal.Answer?

    init(bundleIdentifier: String, center: DistributedNotificationCenter = .default()) {
        self.bundleIdentifier = bundleIdentifier
        self.center = center
    }

    var isAppRunning: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).contains { !$0.isTerminated }
    }

    func send(_ request: SeatsRequest, at time: Date) {
        if let observer { center.removeObserver(observer) }
        answer = nil
        requestID = UUID().uuidString
        observer = center.addObserver(
            forName: SeatsSignal.replyName(bundleIdentifier: bundleIdentifier), object: requestID, queue: .main
        ) { [weak self] notification in
            let answer = SeatsSignal.answer(in: notification.userInfo)
            MainActor.assumeIsolated { self?.record(answer) }
        }
        center.postNotificationName(
            SeatsSignal.requestName(bundleIdentifier: bundleIdentifier), object: requestID,
            userInfo: SeatsSignal.userInfo(request, sentAt: time), deliverImmediately: true)
    }

    private func record(_ next: SeatsSignal.Answer?) {
        if case .finished? = answer { return }
        if let next { answer = next }
    }

    isolated deinit {
        if let observer { center.removeObserver(observer) }
    }
}
