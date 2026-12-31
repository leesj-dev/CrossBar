import CrossBarMessages
import Foundation

/// How much of a body a request may have, and how long that may take.
struct BodyLimit: Equatable {
    var longest: Int
    var within: Duration
    var timeout = Failure.badRequest
}

private let longestBody = 4096
/// What a Mac says about itself holds a month of costs.
private let longestReport = 2 * 1024 * 1024
private let arriveWithin = Duration.seconds(10)
/// For what a Mac says about itself, which can take a while on a slow connection.
private let reportWithin = Duration.seconds(MacTiming.report)

private let policy = "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; "
    + "img-src 'self' data:; font-src data:; connect-src 'self'; manifest-src 'self'; form-action 'self'; "
    + "base-uri 'none'; frame-ancestors 'none'"

extension Route {
    var bodyLimit: BodyLimit {
        switch self {
        case .mac(.state), .mac(.read), .mac(.store):
            BodyLimit(longest: longestReport, within: reportWithin, timeout: .requestTimeout)
        case .mac(.pair), .mac(.updates), .mac(.request), .mac(.change), .mac(.leave), .mac(.name), .mac(.invite),
             .mac(.cancelInvitation), .mac(.hub), .mac(.archive), .mac(.handOver), .mac(.giveUp):
            BodyLimit(longest: longestBody, within: arriveWithin, timeout: .requestTimeout)
        case .file, .limits, .refresh, .history, .burnRate, .usage, .apps, .readChange, .requestChange:
            BodyLimit(longest: longestBody, within: arriveWithin)
        }
    }
}

extension ServerState {
    /// Checks a request with a body before the body is read. Throws the `Failure` to answer with.
    func bodyLimit(_ head: RequestHead) throws -> BodyLimit {
        do {
            return try check(head).route.bodyLimit
        } catch {
            throw failure(of: error)
        }
    }

    /// Whether the request waits for news (`GET /api/v1/mac/updates`), and so may take 25 seconds to answer.
    static func isForNews(_ head: RequestHead) -> Bool {
        (try? Route(method: head.method, path: head.path) { _ in false }) == .mac(.updates)
    }

    /// Notes that the Mac that sent this request for news waits, which is what makes it online. Nothing if it is refused.
    func noteWaiting(_ head: RequestHead, now: Int) {
        do {
            if let mac = try check(head).mac?.mac { isWaiting(mac: mac, now: now) }
        } catch {
            _ = failure(of: error)
        }
    }

    /// Answers a request whose body has arrived. Never throws: errors become answers. All headers are set.
    func respond(_ head: RequestHead, body: Data, now: Int) -> Reply {
        let reply: Reply
        do {
            // Checked again after the body: a Mac may have been removed, or guests shut out, since.
            reply = try answer(check(head), head, body: body, now: now)
        } catch {
            reply = failure(of: error).reply
        }
        tellMacs(now: now)
        return Self.secured(reply)
    }

    /// An answer to a request that was refused before its body was read, with the headers that every answer carries.
    static func refused(_ failure: Failure) -> Reply { secured(failure.reply) }

    /// The log says what went wrong inside. Whoever asked doesn't learn it.
    private func failure(of error: any Error) -> Failure {
        if let failure = error as? Failure { return failure }
        logDatabase(error)
        return .internalError
    }

    /// Adds the headers that every answer carries.
    private static func secured(_ reply: Reply) -> Reply {
        var reply = reply
        reply.headers.set("x-content-type-options", "nosniff")
        reply.headers.set("referrer-policy", "no-referrer")
        reply.headers.set("x-frame-options", "DENY")
        reply.headers.set("content-security-policy", policy)
        return reply
    }
}
