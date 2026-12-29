import CrossBarAccounts
import Foundation

/// Answers `crossbar refresh` (see `LimitsRefreshSignal`). Any process on the Mac can post the request, and
/// all it can do is start the refresh the Refresh button would start; the replies say nothing about usage.
@MainActor
final class LimitsRefreshListener: NSObject {
    private let center: DistributedNotificationCenter
    private let replyName: Notification.Name
    private let refresh: @MainActor ([String]) async -> Void
    private var isListening = false

    init(
        bundleIdentifier: String,
        center: DistributedNotificationCenter = .default(),
        refresh: @escaping @MainActor ([String]) async -> Void
    ) {
        self.center = center
        replyName = LimitsRefreshSignal.replyName(bundleIdentifier: bundleIdentifier)
        self.refresh = refresh
        super.init()
        // A menu bar app is never active, so a request must not wait for activation.
        center.addObserver(
            self,
            selector: #selector(receive(_:)),
            name: LimitsRefreshSignal.requestName(bundleIdentifier: bundleIdentifier),
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        isListening = true
    }

    func stop() {
        guard isListening else { return }
        center.removeObserver(self)
        isListening = false
    }

    @objc private nonisolated func receive(_ notification: Notification) {
        guard let requestID = notification.object as? String, UUID(uuidString: requestID) != nil,
              let accountIDs = LimitsRefreshSignal.accountIDs(in: notification.userInfo) else { return }
        MainActor.assumeIsolated { handle(requestID: requestID, accountIDs: accountIDs) }
    }

    func handle(requestID: String, accountIDs: [String]) {
        AppLog.notice(.refresh, "refresh requested from the command line (\(accountIDs.count) accounts)")
        reply(.accepted, to: requestID)
        Task { [refresh] in
            await refresh(accountIDs)
            self.reply(.finished, to: requestID)
        }
    }

    private func reply(_ state: LimitsRefreshSignal.State, to requestID: String) {
        center.postNotificationName(
            replyName,
            object: requestID,
            userInfo: [LimitsRefreshSignal.stateKey: state.rawValue],
            deliverImmediately: true
        )
    }
}
