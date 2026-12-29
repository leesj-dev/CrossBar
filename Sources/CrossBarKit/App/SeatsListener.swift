import CrossBarAccounts
import CrossBarSeats
import Foundation

/// Answers `crossbar accounts` and `crossbar switch` (see `SeatsSignal`). Any process of the user can post a
/// request, and all it can do is what running those commands does.
@MainActor
final class SeatsListener: NSObject {
    private let center: DistributedNotificationCenter
    private let replyName: Notification.Name
    private let answer: @MainActor (SeatsRequest) async -> SeatsReply
    private var isListening = false

    init(
        bundleIdentifier: String,
        center: DistributedNotificationCenter = .default(),
        answer: @escaping @MainActor (SeatsRequest) async -> SeatsReply
    ) {
        self.center = center
        replyName = SeatsSignal.replyName(bundleIdentifier: bundleIdentifier)
        self.answer = answer
        super.init()
        // A menu bar app is never active, so a request must not wait for activation.
        center.addObserver(
            self,
            selector: #selector(receive(_:)),
            name: SeatsSignal.requestName(bundleIdentifier: bundleIdentifier),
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
              let request = SeatsSignal.request(in: notification.userInfo, now: Date()) else { return }
        MainActor.assumeIsolated { handle(requestID: requestID, request) }
    }

    func handle(requestID: String, _ request: SeatsRequest) {
        switch request {
        case .state: break
        case .use(let app, _, _): AppLog.notice(.auth, "account change of \(app.displayName) requested from the command line")
        case .useEverywhere(let kind, _): AppLog.notice(.auth, "\(kind.rawValue) account change requested from the command line")
        }
        reply(.accepted, to: requestID)
        Task { [answer] in
            self.reply(.finished(await answer(request)), to: requestID)
        }
    }

    private func reply(_ answer: SeatsSignal.Answer, to requestID: String) {
        center.postNotificationName(
            replyName, object: requestID, userInfo: SeatsSignal.userInfo(answer), deliverImmediately: true)
    }
}
