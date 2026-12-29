import CrossBarServer
import Foundation

/// What `LinkServer` needs of a server. Tests have their own.
protocol ServerRun: Sendable {
    /// For one reader. It ends after `stop`.
    var events: AsyncStream<LinkEvent> { get }
    /// Call it once.
    func start(_ hello: LinkHello) async throws(ServerFailure)
    /// Messages are handled in the order they are sent, after `start`.
    func send(_ message: LinkMessage)
    func beginTakingOver(id: String, name: String) async throws -> String
    func takePage(_ page: Data, firstFrom hub: String?) async throws
    func stopTakingOver() async throws
    /// Has let go of everything when it returns, also after a `start` that failed.
    func stop() async
}

extension LocalServer: ServerRun {}
