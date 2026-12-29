import Foundation

enum DeviceCodePollResult<Value: Sendable>: Sendable {
    case pending
    case slowDown
    case complete(Value)
    case failed(String)

    /// A server error or a rate limit answers nothing about the sign-in, so the poll goes on until the code
    /// expires. Nil for any other status.
    static func retrying(_ response: HTTPResponse) -> Self? {
        guard response.statusCode == 429 || response.statusCode >= 500 else { return nil }
        AppLog.warn(.auth, "device sign-in poll returned HTTP \(response.statusCode); polling again")
        return response.statusCode == 429 ? .slowDown : .pending
    }
}

enum DeviceCodePoller {
    static func poll<Value: Sendable>(
        interval: TimeInterval,
        expiresIn: TimeInterval,
        now: @escaping @Sendable () -> Date = Date.init,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(for: .seconds(seconds))
        },
        request: @escaping @Sendable () async throws -> DeviceCodePollResult<Value>
    ) async throws -> Value {
        let deadline = now().addingTimeInterval(expiresIn)
        var delay = max(1, interval)
        var networkError: URLError?
        while now() < deadline {
            try Task.checkCancellation()
            let result: DeviceCodePollResult<Value>
            do {
                result = try await request()
                networkError = nil
            } catch let error as URLError {
                AppLog.warn(.auth, "device sign-in poll failed; polling again: \(error.localizedDescription)")
                networkError = error
                result = .pending
            }
            switch result {
            case .pending:
                break
            case .slowDown:
                delay += 5
            case .complete(let value):
                return value
            case .failed(let message):
                throw LoginError.failed(message)
            }
            try await sleep(min(delay, max(0, deadline.timeIntervalSince(now()))))
        }
        throw networkError ?? LoginError.failed("Device sign-in expired.")
    }
}
