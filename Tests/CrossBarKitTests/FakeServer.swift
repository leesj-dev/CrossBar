import Foundation
import os
@testable import CrossBarKit
@testable import CrossBarLink

/// A server that only exists here: it is ready as soon as it is greeted, notes what it is told and says what the
/// test wants.
final class FakeServer: ProgramRun {
    let events: AsyncStream<ProgramEvent>
    private let report: AsyncStream<ProgramEvent>.Continuation
    private let state = OSAllocatedUnfairLock<(sent: [Data], hasEnded: Bool)>(initialState: ([], false))

    init() { (events, report) = AsyncStream.makeStream(of: ProgramEvent.self) }

    func say(_ line: String) { report.yield(.line(Data(line.utf8))) }

    func end(_ status: Int32) {
        guard state.withLock({ state in defer { state.hasEnded = true }; return !state.hasEnded }) else { return }
        report.yield(.ended(status))
        report.finish()
    }

    var lines: [String] { state.withLock { $0.sent }.map { String(decoding: $0, as: UTF8.self) } }
    var sent: [[String: Any]] {
        state.withLock { $0.sent }.compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }
    var types: [String] { sent.compactMap { $0["type"] as? String } }
    func last(_ type: String) -> [String: Any]? { sent.last { $0["type"] as? String == type } }
    func forget() { state.withLock { $0.sent = [] } }

    var hasEnded: Bool { state.withLock { $0.hasEnded } }

    func send(_ line: Data) {
        let isGreeting = state.withLock { $0.sent.append(line); return $0.sent.count == 1 }
        guard isGreeting, let hello = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], hello["type"] as? String == "hello"
        else { return }
        let port = hello["phone"] as? Bool == true || hello["macs"] as? Bool == true ? #","port":5000"# : ""
        say(#"{"type":"ready","protocol":1,"version":"0.1.0","history_since":1797033600\#(port)}"#)
        say(#"{"type":"devices","devices":[]}"#)
    }

    func closeInput() { end(0) }
    func terminate() { end(-15) }
    func kill() { end(-9) }
}

/// A Tailscale that publishes whatever it is asked to, or says why not.
final class FakeTailscale: TailscaleCommands {
    private let state = OSAllocatedUnfairLock<(status: String, runs: [(port: Int, target: String, run: FakeServer)])>(
        initialState: (FakeTailscale.running, []))
    private let host: String

    init(host: String = "test-mac.example.ts.net") {
        self.host = host
        set(status: Self.running.replacingOccurrences(of: "test-mac.example.ts.net", with: host))
    }

    static let running = """
        {"BackendState":"Running","Self":{"DNSName":"test-mac.example.ts.net."},"CertDomains":["test-mac.example.ts.net"],
         "CurrentTailnet":{"MagicDNSEnabled":true}}
        """

    func set(status: String) { state.withLock { $0.status = status } }
    var runs: [FakeServer] { state.withLock { $0.runs.map(\.run) } }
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
        let run = FakeServer()
        state.withLock { $0.runs.append((port, target, run)) }
        return run
    }
}

/// The servers a store started, one after another.
final class FakeServers: Sendable {
    private let started = OSAllocatedUnfairLock<[FakeServer]>(initialState: [])
    let tailscale = FakeTailscale()

    var all: [FakeServer] { started.withLock { $0 } }
    var current: FakeServer? { all.last }

    @MainActor
    func store(
        _ defaults: UserDefaults, tailscaleApp: URL? = nil, storage: MainMacStorage? = nil, usageFile: OtherMacsUsageFile? = nil,
        transport: (any MacTransport)? = nil, changeEnds: Duration = .seconds(220)
    ) -> LinkStore {
        let program = ServerProgram(locate: { URL(fileURLWithPath: "/fake") }, dataFolder: URL(fileURLWithPath: "/fake-data"))
        let server = LinkServer(program: program, start: { [started] _ in
            let server = FakeServer()
            started.withLock { $0.append(server) }
            return server
        })
        return LinkStore(
            defaults: defaults, server: server, publisher: PhonePublisher(commands: tailscale), tailscaleApp: { tailscaleApp },
            storage: storage, usageFile: usageFile, transport: transport, changeEnds: changeEnds)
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
