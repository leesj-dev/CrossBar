import Foundation

package struct RefreshBackoff: Equatable {
    var failures: Int
    package var retryAt: Date
    package var providerAsked: Bool
    package var message: String

    package func holds(at now: Date, forced: Bool) -> Bool {
        now < retryAt && (providerAsked || !forced)
    }

    package static func after(_ failure: RefreshFailure, previous: RefreshBackoff?, now: Date) -> RefreshBackoff {
        let failures = previous?.failures ?? 0
        switch failure.kind {
        case .unreachable, .offline, .postponed:
            return RefreshBackoff(failures: failures, retryAt: now + RefreshSetting.failureBackoffBase, providerAsked: false, message: failure.message)
        case .refused:
            return RefreshBackoff(failures: failures + 1, retryAt: now + delay(failures: failures + 1), providerAsked: false, message: failure.message)
        case .rateLimited(let retryAfter):
            let wait = retryAfter ?? delay(failures: failures + 1)
            return RefreshBackoff(failures: failures + 1, retryAt: now + wait, providerAsked: true, message: failure.message)
        }
    }

    static func delay(failures: Int) -> TimeInterval {
        let doublings = Double(min(max(failures - 1, 0), 16))
        return min(RefreshSetting.failureBackoffBase * pow(2, doublings), RefreshSetting.failureBackoffCap)
    }
}
