import Network
import os
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

/// Provider responses carry emails, org ids, and usage, and every read must reach the provider, so the
/// client's session keeps no URL cache, on disk or in memory.
final class HTTPClientCacheTests: XCTestCase {
    /// Every account shares one session, so a cookie one account's read was given must never go out with another's.
    func testTheSessionKeepsNoCookieAndStillSendsOneTheRequestCarries() async throws {
        let server = try await CookieServer()
        defer { server.stop() }
        let session = URLSession(configuration: URLSessionHTTPClient.sessionConfiguration())
        defer { session.invalidateAndCancel() }

        _ = try await session.data(from: server.url)
        _ = try await session.data(from: server.url)
        var own = URLRequest(url: server.url)
        own.setValue("account=mine", forHTTPHeaderField: "Cookie")
        _ = try await session.data(for: own)

        XCTAssertEqual(server.cookies, [nil, nil, "account=mine"])
    }

    func testTheSessionCachesNoResponse() {
        let configuration = URLSessionHTTPClient.sessionConfiguration()
        XCTAssertNil(configuration.urlCache)
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
    }
}

/// A loopback server that hands out a cookie with every answer and notes the `Cookie` header of each request.
private final class CookieServer: Sendable {
    private let listener: NWListener
    private let seen = OSAllocatedUnfairLock(initialState: [String?]())
    var cookies: [String?] { seen.withLock { $0 } }
    var url: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/")! }

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [seen] connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                let lines = String(decoding: data ?? Data(), as: UTF8.self).components(separatedBy: "\r\n")
                let cookie = lines.first { $0.lowercased().hasPrefix("cookie:") }
                    .map { String($0.dropFirst("cookie:".count)).trimmingCharacters(in: .whitespaces) }
                seen.withLock { $0.append(cookie) }
                let reply = "HTTP/1.1 200 OK\r\nSet-Cookie: account=theirs; Path=/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { [listener] state in
                guard case .ready = state else { return }
                listener.stateUpdateHandler = nil
                ready.resume()
            }
            listener.start(queue: .global())
        }
    }

    func stop() { listener.cancel() }
}
