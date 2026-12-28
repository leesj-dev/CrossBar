import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import Synchronization

/// HTTP on 127.0.0.1. Requests come from anyone in the tailnet and from any program on this Mac, so everything about them
/// is bounded: how many, how large and how long. Each connection carries one request.
struct HTTPListener: Sendable {
    /// The open connections.
    private final class Connections: Sendable {
        private let open = Mutex<[ObjectIdentifier: any Channel]>([:])

        /// False when all places are taken.
        func add(_ channel: any Channel, limit: Int) -> Bool {
            let isAdded = open.withLock { open in
                guard open.count < limit else { return false }
                open[ObjectIdentifier(channel)] = channel
                return true
            }
            if isAdded {
                channel.closeFuture.whenComplete { [self] _ in
                    _ = self.open.withLock { $0.removeValue(forKey: ObjectIdentifier(channel)) }
                }
            }
            return isAdded
        }

        var all: [any Channel] { open.withLock { Array($0.values) } }
    }

    private struct NoPlace: Error {}

    let port: Int
    private let channel: any Channel
    private let connections: Connections

    static func open(server: LocalServer, timing: ServerTiming) async throws -> HTTPListener {
        // One thread for all of them: they only pass bytes on.
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let connections = Connections()
        let channel = try await ServerBootstrap(group: loop)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .serverChannelInitializer { channel in
                // Too many open files, for example. Trying again at once would only keep the processor busy.
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(AcceptBackoffHandler(shouldForwardIOErrorCaught: false))
                }
            }
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    guard connections.add(channel, limit: timing.connections) else { throw NoPlace() }
                    var limits = NIOHTTPDecoderLimitConfiguration()
                    limits.maxHeaderFieldSize = 32 * 1024
                    limits.maxHeaderListSize = 64 * 1024
                    limits.maxHeaderFieldCount = 100
                    let decoder = HTTPRequestDecoder(
                        leftOverBytesStrategy: .dropBytes, informationalResponseStrategy: .drop, limitConfiguration: limits)
                    try channel.pipeline.syncOperations.addHandlers(
                        HTTPResponseEncoder(), ByteToMessageHandler(decoder), Connection(server: server, timing: timing))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        guard let port = channel.localAddress?.port else {
            try? await channel.close()
            throw IOError(errnoCode: EADDRNOTAVAIL, reason: "no port")
        }
        return HTTPListener(port: port, channel: channel, connections: connections)
    }

    /// Closes the listener and every connection, and waits until they are closed.
    func close() async {
        channel.close(promise: nil)
        try? await channel.closeFuture.get()
        // Nothing more is accepted, and what was is in the list once the loop has come this far.
        try? await channel.eventLoop.submit {}.get()
        let open = connections.all
        for connection in open { connection.close(promise: nil) }
        for connection in open { try? await connection.closeFuture.get() }
    }

    /// Why it can't listen, without the address.
    static func reason(_ error: any Error) -> String {
        (error as? IOError).map { String(cString: strerror($0.errnoCode)) } ?? "unexpected error"
    }
}

/// One connection and its one request. Everything here happens on the loop of the connection.
private final class Connection: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private enum Phase {
        case headers
        /// The server looks at the head of a request with a body.
        case checking
        case body(longest: Int)
        /// Takes what is left of a refused body, within bounds. Closing a connection with unread data resets it, and the
        /// answer could be lost.
        case discarding(Failure, left: Int)
        /// The request is complete or given up: what comes now is ignored.
        case answering
    }

    /// How much of a refused body is read.
    private static let longestRefusedBody = 64 * 1024

    private let server: LocalServer
    private let timing: ServerTiming
    private var context: ChannelHandlerContext?
    private var phase = Phase.headers
    private var request: RequestHead?
    private var version = HTTPVersion.http1_1
    private var expectsContinue = false
    private var content = Data()
    private var isComplete = false
    private var isSent = false
    private var deadline: Scheduled<Void>?
    private var end: Scheduled<Void>?
    private var news: Task<Void, Never>?

    init(server: LocalServer, timing: ServerTiming) {
        self.server = server
        self.timing = timing
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        deadline = schedule(timing.headersWithin) { $0.context?.close(promise: nil) }
        end = schedule(timing.connectionEndsAfter) { $0.context?.close(promise: nil) }
    }

    func handlerRemoved(context: ChannelHandlerContext) { finish() }

    func channelInactive(context: ChannelHandlerContext) {
        finish()
        context.fireChannelInactive()
    }

    private func finish() {
        deadline?.cancel()
        end?.cancel()
        news?.cancel()
        context = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let head): take(head)
        case .body(let buffer):
            switch phase {
            case .checking, .body:
                content.append(contentsOf: buffer.readableBytesView)
                advance()
            case .discarding(let failure, let left):
                if buffer.readableBytes >= left {
                    refuse(failure, discards: false)
                } else {
                    phase = .discarding(failure, left: left - buffer.readableBytes)
                }
            case .headers, .answering: break
            }
        case .end:
            isComplete = true
            if case .discarding(let failure, _) = phase { refuse(failure, discards: false) } else { advance() }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        if error is IOError { return context.close(promise: nil) }
        switch phase {
        case .headers, .checking, .body: send(ServerState.refused(.badRequest))
        case .discarding(let failure, _): refuse(failure, discards: false)
        // What follows a request counts for nothing.
        case .answering: break
        }
    }

    private func take(_ head: HTTPRequestHead) {
        guard case .headers = phase else { return }
        deadline?.cancel()
        version = head.version
        expectsContinue = head.version == .http1_1 && head.headers["expect"].contains { $0.lowercased() == "100-continue" }
        let request = RequestHead(
            method: head.method.rawValue, target: head.uri, headers: Headers(head.headers.map { ($0.name, $0.value) }))
        self.request = request
        if ServerState.isForNews(request) {
            phase = .answering
            news = ask { await $0.news(request) } then: { $0.send($1) }
        } else if head.method == .POST || head.method == .PUT {
            phase = .checking
            // Nobody unknown gets a body looked at, and it waits in the socket until that is decided.
            setReads(false)
            _ = ask { await $0.bodyLimit(request) } then: { $0.checked($1) }
        } else {
            answer(request, body: Data())
        }
    }

    private func checked(_ result: Result<BodyLimit, Failure>) {
        guard case .checking = phase else { return }
        // Also a refused body is read, so it is asked for too.
        if expectsContinue, !isComplete, let context {
            context.writeAndFlush(wrapOutboundOut(.head(HTTPResponseHead(version: version, status: .continue))), promise: nil)
        }
        setReads(true)
        switch result {
        case .success(let limit):
            phase = .body(longest: limit.longest)
            if !isComplete {
                deadline = schedule(min(limit.within, timing.longestBodyWait)) { $0.refuse(.badRequest) }
            }
            advance()
        case .failure(let failure):
            refuse(failure)
        }
    }

    private func advance() {
        guard case .body(let longest) = phase, let request else { return }
        if content.count > longest {
            refuse(.tooLarge)
        } else if isComplete {
            deadline?.cancel()
            answer(request, body: content)
        }
    }

    private func refuse(_ failure: Failure, discards: Bool = true) {
        deadline?.cancel()
        content = Data()
        guard discards, !isComplete else { return send(ServerState.refused(failure)) }
        phase = .discarding(failure, left: Self.longestRefusedBody)
        deadline = schedule(timing.discardWithin) { $0.refuse(failure, discards: false) }
    }

    private func answer(_ request: RequestHead, body: Data) {
        phase = .answering
        _ = ask { await $0.respond(request, body: body) } then: { $0.send($1) }
    }

    private func send(_ reply: Reply) {
        guard let context, !isSent else { return }
        isSent = true
        phase = .answering
        deadline?.cancel()
        let hasBody = reply.status != 204 && reply.status != 304
        var headers = HTTPHeaders(reply.headers.fields.map { ($0.name, $0.value) })
        if hasBody { headers.replaceOrAdd(name: "content-length", value: String(reply.body.count)) }
        headers.replaceOrAdd(name: "connection", value: "close")
        headers.replaceOrAdd(name: "date", value: Self.date())
        let head = HTTPResponseHead(version: version, status: HTTPResponseStatus(statusCode: reply.status), headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        if hasBody, request?.method != "HEAD", !reply.body.isEmpty {
            context.write(wrapOutboundOut(.body(.byteBuffer(context.channel.allocator.buffer(bytes: reply.body)))), promise: nil)
        }
        let channel = context.channel
        context.writeAndFlush(wrapOutboundOut(.end(nil))).whenComplete { _ in channel.close(promise: nil) }
    }

    private func setReads(_ reads: Bool) {
        try? context?.channel.syncOptions?.setOption(.autoRead, value: reads)
    }

    private func schedule(_ delay: Duration, _ work: @escaping (Connection) -> Void) -> Scheduled<Void>? {
        guard let loop = context?.eventLoop else { return nil }
        let bound = NIOLoopBound((self, work), eventLoop: loop)
        return loop.scheduleTask(in: TimeAmount(delay)) {
            let (connection, work) = bound.value
            work(connection)
        }
    }

    /// Asks the server and comes back to the loop. Without an answer the server is stopping.
    private func ask<Answer: Sendable>(
        _ question: @escaping @Sendable (LocalServer) async -> Answer?, then: @escaping @Sendable (Connection, Answer) -> Void
    ) -> Task<Void, Never>? {
        guard let loop = context?.eventLoop else { return nil }
        let bound = NIOLoopBound(self, eventLoop: loop)
        return Task { [server] in
            let answer = await question(server)
            loop.execute {
                // The connection may be closed by now.
                guard let context = bound.value.context else { return }
                guard let answer else { return context.close(promise: nil) }
                then(bound.value, answer)
            }
        }
    }

    /// As `Date` has it.
    private static func date() -> String {
        var seconds = time(nil)
        var parts = tm()
        gmtime_r(&seconds, &parts)
        let days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        return String(
            format: "%@, %02d %@ %d %02d:%02d:%02d GMT", days[Int(parts.tm_wday)], parts.tm_mday, months[Int(parts.tm_mon)],
            Int(parts.tm_year) + 1900, parts.tm_hour, parts.tm_min, parts.tm_sec)
    }
}
