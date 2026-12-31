import CrossBarLinkLines
import CrossBarServer
import Foundation
import os
@testable import CrossBarAccounts
@testable import CrossBarKit
@testable import CrossBarLink

/// A server that only exists here: it is ready as soon as it is greeted, notes what it is told and says what the
/// test wants, both as the lines of JSON that stand for the messages.
final class FakeServer: ServerRun {
    let events: AsyncStream<LinkEvent>
    private let report: AsyncStream<LinkEvent>.Continuation
    private let state = OSAllocatedUnfairLock<(sent: [LinkMessage], hasEnded: Bool)>(initialState: ([], false))
    private let failure: ServerFailure?

    /// With a `failure` it doesn't start.
    init(failure: ServerFailure? = nil) {
        (events, report) = AsyncStream.makeStream(of: LinkEvent.self)
        self.failure = failure
    }

    func say(_ line: String) {
        if let event = try! LinkEvent.parse(Data(line.utf8)) { report.yield(event) }
    }

    /// It stopped, or ended by itself.
    func end() {
        state.withLock { $0.hasEnded = true }
        report.finish()
    }

    private var written: [Data] { state.withLock { $0.sent }.map { try! $0.line() } }
    var lines: [String] { written.map { String(decoding: $0, as: UTF8.self) } }
    var sent: [[String: Any]] { written.compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } }
    var types: [String] { sent.compactMap { $0["type"] as? String } }
    func last(_ type: String) -> [String: Any]? { sent.last { $0["type"] as? String == type } }
    func forget() { state.withLock { $0.sent = [] } }

    var hasEnded: Bool { state.withLock { $0.hasEnded } }

    func start(_ hello: LinkHello) async throws(ServerFailure) {
        send(.hello(hello))
        if let failure { throw failure }
        let port = hello.phone || hello.macs ? #","port":5000"# : ""
        say(#"{"type":"ready","protocol":1,"version":"0.1.0","history_since":1797033600\#(port)}"#)
        say(#"{"type":"devices","devices":[]}"#)
    }

    func send(_ message: LinkMessage) { state.withLock { $0.sent.append(message) } }

    struct Move {
        var starts = 0
        var pages: [String?] = []
        var stops = 0
        var failures = 0
    }

    let move = OSAllocatedUnfairLock(initialState: Move())
    private let step = AsyncStream<Void>.makeStream()
    func proceed() { step.continuation.yield(()) }
    var progress: Move { move.withLock { $0 } }

    func beginTakingOver(id: String, name: String) async throws -> String {
        move.withLock { $0.starts += 1 }
        var iterator = step.stream.makeAsyncIterator()
        _ = await iterator.next()
        try Task.checkCancellation()
        return "token"
    }

    func takePage(_ page: Data, firstFrom hub: String?) async throws {
        move.withLock { $0.pages.append(hub) }
        var iterator = step.stream.makeAsyncIterator()
        _ = await iterator.next()
        try Task.checkCancellation()
    }

    func stopTakingOver() async throws {
        try move.withLock {
            $0.stops += 1
            if $0.failures > 0 {
                $0.failures -= 1
                throw URLError(.cannotWriteToFile)
            }
        }
    }

    func stop() async { end() }
}

/// A command that only exists here. It ends when its input is closed.
final class FakeCommand: ProgramRun {
    let events: AsyncStream<ProgramEvent>
    private let report: AsyncStream<ProgramEvent>.Continuation
    private let state = OSAllocatedUnfairLock(initialState: false)

    init() { (events, report) = AsyncStream.makeStream(of: ProgramEvent.self) }

    func end(_ status: Int32) {
        guard state.withLock({ hasEnded in defer { hasEnded = true }; return !hasEnded }) else { return }
        report.yield(.ended(status))
        report.finish()
    }

    var hasEnded: Bool { state.withLock { $0 } }

    func closeInput() { end(0) }
}

/// A Tailscale that publishes whatever it is asked to, or says why not.
final class FakeTailscale: TailscaleCommands {
    private let state = OSAllocatedUnfairLock<(status: String, runs: [(port: Int, target: String, run: FakeCommand)])>(
        initialState: (FakeTailscale.running, []))
    private let host: String

    init(host: String = "test-mac.example.ts.net") {
        self.host = host
        set(status: Self.running.replacingOccurrences(of: "test-mac.example.ts.net", with: host))
    }

    static let running = """
    {"BackendState":"Running","Self":{"DNSName":"test-mac.example.ts.net.","UserID":1},"CertDomains":["test-mac.example.ts.net"],
     "CurrentTailnet":{"MagicDNSEnabled":true},"User":{"1":{"LoginName":"me@example.com"}}}
    """

    func set(status: String) { state.withLock { $0.status = status } }
    var runs: [FakeCommand] { state.withLock { $0.runs.map(\.run) } }
    /// Where the last address leads.
    var target: String? { state.withLock { $0.runs.last?.target } }

    func find() -> URL? { URL(fileURLWithPath: "/fake/tailscale") }

    func status(_ program: URL) async -> TailscaleStatus? {
        try? JSONDecoder().decode(TailscaleStatus.self, from: Data(state.withLock { $0.status }.utf8))
    }

    func services(_ program: URL) async -> TailscaleServices? {
        let runs = state.withLock { $0.runs }.filter { !$0.run.hasEnded }
        return TailscaleServices(
            TCP: Dictionary(uniqueKeysWithValues: runs.map { (String($0.port), .init()) }),
            Web: Dictionary(uniqueKeysWithValues: runs.map {
                ("\(host):\($0.port)", .init(Handlers: ["/": .init(Proxy: $0.target)]))
            }))
    }

    func serve(_ program: URL, port: Int, target: String) throws -> any ProgramRun {
        let run = FakeCommand()
        state.withLock { $0.runs.append((port, target, run)) }
        return run
    }
}

/// The servers a store started, one after another.
final class FakeServers: Sendable {
    private let started = OSAllocatedUnfairLock<[FakeServer]>(initialState: [])
    private let failure = OSAllocatedUnfairLock<ServerFailure?>(initialState: nil)
    let tailscale = FakeTailscale()

    var all: [FakeServer] { started.withLock { $0 } }
    var current: FakeServer? { all.last }
    /// Every server that is made from now on fails to start like this.
    func fail(_ reason: ServerFailure) { failure.withLock { $0 = reason } }

    @MainActor
    func store(
        _ defaults: UserDefaults, tailscaleApp: URL? = nil, storage: MainMacStorage? = nil, otherMacsFile: OtherMacsFile? = nil,
        transport: (any MacTransport)? = nil, changeEnds: Duration = .seconds(220), isMacShared: Bool = false
    ) -> LinkStore {
        let server = LinkServer(make: { [started, failure] in
            let server = FakeServer(failure: failure.withLock { $0 })
            started.withLock { $0.append(server) }
            return server
        })
        return LinkStore(
            defaults: defaults, server: server, publisher: PhonePublisher(commands: tailscale), tailscaleApp: { tailscaleApp },
            storage: storage, otherMacsFile: otherMacsFile, transport: transport, changeEnds: changeEnds,
            isMacShared: isMacShared)
    }
}

/// A main Mac that knows one code and one token, and has nothing new after its first answer.
final class FakeMainMac: MacTransport {
    static let token = "0123456789-secret"

    struct State {
        var requests: [String] = []
        var isReachable = true
        var macs = #"[{"id":"5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10","name":"Mac mini","online":true,"apps":[],"names":{}}]"#
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    func set(_ change: @Sendable (inout State) -> Void) { state.withLock(change) }
    var requests: [String] { state.withLock { $0.requests } }

    func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        let path = request.url!.path(), method = request.httpMethod!
        let now = state.withLock { state in
            state.requests.append("\(method) \(path)")
            return state
        }
        guard now.isReachable else { throw URLError(.cannotConnectToHost) }
        func answer(_ status: Int, _ body: String) -> (Int, Data) { (status, Data(body.utf8)) }
        if path.hasSuffix("/pair") {
            let body = String(decoding: request.httpBody!, as: UTF8.self)
            guard body.contains("7K3M-Q9TD") else {
                return answer(403, #"{"code":"wrong_code","error":"That code isn't right. Check it on your Mac."}"#)
            }
            return answer(200, #"{"token":"\#(Self.token)","mac":{"id":"5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10","name":"Mac mini"}}"#)
        }
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer \(Self.token)" else {
            return answer(401, #"{"code":"not_paired","error":"This Mac isn't connected."}"#)
        }
        if path.hasSuffix("/usage"), method == "GET" {
            let part = #"[1798383600,"codex","m","codex:a",1,7,0,0,0,0.5,1,7]"#
            return answer(200, #"{"revision":"s.1","is_all":true,"is_last":true,"days":[{"mac":"5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10","day":20814,"parts":[\#(part)]}]}"#)
        }
        if path.hasSuffix("/invite"), method == "POST" { return answer(200, #"{"code":"AAAA-BBBB","expires_at":4000000000}"#) }
        guard path.hasSuffix("/updates") else { return answer(200, "{}") }
        if request.url!.query() == "after=v1" {
            try await Task.sleep(for: .milliseconds(50))
            return answer(204, "")
        }
        return answer(200, #"{"version":"v1","wants_state":true,"macs":\#(now.macs),"changes":[],"requests":[],"usage":"s.1","own":{"name":"MacBook","named_at":0},"take_over":false}"#)
    }
}
