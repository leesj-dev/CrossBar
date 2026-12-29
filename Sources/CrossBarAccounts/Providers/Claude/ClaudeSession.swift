import Foundation

/// A Claude login's 429 window. Anthropic budgets its usage endpoint per account (about 30 requests an
/// hour, shared with Claude Code and every other monitor on it) and holds a penalty on its own side for
/// up to an hour, so the window outlives a relaunch and nothing goes to the account inside it.
struct ClaudeRateLimitWindow: Codable, Equatable {
    var until: Date
    var strikes: Int
}

struct ClaudeResetGrantsCheck {
    var status: ClaudeResetGrantStatus?
}

struct ClaudeResetGrantsState {
    /// This launch's last answer; a failed read keeps it.
    var check: ClaudeResetGrantsCheck?
    var askedAt: Date?
    /// The read underway, which every card on the login and Use wait for instead of sending their own.
    var reading: Task<Void, Error>?
    var claimEpoch = 0

    func isOlder(than age: TimeInterval, at now: Date) -> Bool {
        askedAt.map { now.timeIntervalSince($0) >= age } ?? true
    }

    /// The grants are read again on the next pass rather than in the refresh right behind the claim, so
    /// the claim's own answer stands until then.
    mutating func settleClaim(grantID: String, outcome: ResetClaimOutcome, resetsLeft: Int?, at now: Date) {
        claimEpoch += 1
        askedAt = now.addingTimeInterval(RefreshSetting.interval - RefreshSetting.secondaryReadInterval)
        guard outcome == .success, var status = check?.status,
              let index = status.grants.firstIndex(where: { $0.id == grantID })
        else { return }
        status.grants[index].resetsLeft = max(0, resetsLeft ?? status.grants[index].resetsLeft - 1)
        check?.status = status
    }
}

@MainActor
final class ClaudeSession {
    fileprivate(set) var key: String
    /// The login's identity as soon as it's known, also when another session has it as its `key`.
    fileprivate var claimsKey: String
    private unowned let sessions: ClaudeSessions
    private var usageInFlight: Task<HTTPResponse, Error>?
    var resetGrants = ClaudeResetGrantsState()
    var planRead = SecondaryRead<String>()
    var organizationUUID: String?

    /// Each grant's claim whose answer never arrived, by grant id, with the request id it was sent under. It may have
    /// spent a reset, and only a retry with the same id doesn't spend another, so it is kept across launches.
    var unsettledClaims: [String: String] {
        get { sessions.unsettledClaims[claimsKey] ?? [:] }
        set { sessions.setUnsettledClaims(newValue, for: claimsKey) }
    }

    fileprivate init(key: String, sessions: ClaudeSessions) {
        self.key = key
        claimsKey = key
        self.sessions = sessions
    }

    func wait(at now: Date) -> TimeInterval? {
        guard let until = sessions.windows[key]?.until, now < until else { return nil }
        return until.timeIntervalSince(now)
    }

    func send(at now: Date, _ request: @escaping @MainActor () async throws -> HTTPResponse) async throws -> HTTPResponse {
        if let wait = wait(at: now) { throw ProviderError.rateLimited(retryAfter: wait) }
        let window = sessions.windows[key]
        let response = try await request()
        if response.statusCode == 429 {
            let strikes = (sessions.windows[key]?.strikes ?? 0) + 1
            let wait = max(response.retryAfter(now: now) ?? 0, RefreshBackoff.delay(failures: strikes))
            sessions.setWindow(ClaudeRateLimitWindow(until: now.addingTimeInterval(wait), strikes: strikes), for: key)
            throw ProviderError.rateLimited(retryAfter: wait)
        }
        if response.isSuccess, sessions.windows[key] == window { sessions.setWindow(nil, for: key) }
        return response
    }

    func usage(at now: Date, _ request: @escaping @MainActor () async throws -> HTTPResponse) async throws -> HTTPResponse {
        if let usageInFlight { return try await usageInFlight.value }
        let task = Task { try await self.send(at: now, request) }
        usageInFlight = task
        defer { usageInFlight = nil }
        return try await task.value
    }
}

@MainActor
package final class ClaudeSessions {
    static let storageKey = "crossbar.claudeRateLimits.v1"
    static let unsettledClaimsKey = "crossbar.claudeUnsettledClaims.v1"
    private let defaults: UserDefaults?
    private var sessions: [String: ClaudeSession] = [:]
    fileprivate private(set) var windows: [String: ClaudeRateLimitWindow]
    fileprivate private(set) var unsettledClaims: [String: [String: String]]

    package init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        windows = defaults?.data(forKey: Self.storageKey)
            .flatMap { try? JSONDecoder().decode([String: ClaudeRateLimitWindow].self, from: $0) } ?? [:]
        unsettledClaims = defaults?.dictionary(forKey: Self.unsettledClaimsKey) as? [String: [String: String]] ?? [:]
    }

    func session(for key: String) -> ClaudeSession {
        if let session = sessions[key] { return session }
        let session = ClaudeSession(key: key, sessions: self)
        sessions[key] = session
        return session
    }

    func rekey(_ session: ClaudeSession, to identity: String) {
        if session.claimsKey != identity {
            let unsettled = session.unsettledClaims
            session.unsettledClaims = [:]
            session.claimsKey = identity
            session.unsettledClaims.merge(unsettled) { $1 }
        }
        guard session.key != identity, sessions[identity] == nil else { return }
        sessions[session.key] = nil
        setWindow(nil, for: session.key)
        session.key = identity
        sessions[identity] = session
    }

    fileprivate func setUnsettledClaims(_ claims: [String: String], for key: String) {
        guard (unsettledClaims[key] ?? [:]) != claims else { return }
        unsettledClaims[key] = claims.isEmpty ? nil : claims
        defaults?.set(unsettledClaims, forKey: Self.unsettledClaimsKey)
    }

    fileprivate func setWindow(_ window: ClaudeRateLimitWindow?, for key: String) {
        guard windows[key] != window else { return }
        windows[key] = window
        defaults?.set(try? JSONEncoder().encode(windows), forKey: Self.storageKey)
    }
}
