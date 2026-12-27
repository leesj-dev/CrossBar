import XCTest
@testable import CrossBarLink

/// A Tailscale that only exists here.
private final class FakeTailscale: TailscaleCommands {
    struct State: Sendable {
        var isInstalled = true
        var status: String? = PhonePublisherTests.running
        /// What other services publish: port and target.
        var others: [Int: String] = [443: "http://127.0.0.1:3000", 10_443: "http://127.0.0.1:4363"]
        var isReadable = true
        /// Whether a command that is started gets its address.
        var publishes = true
        var runs: [(port: Int, target: String, run: FakeRun)] = []
        var looks = 0
    }

    let state = Box(State())

    func find() -> URL? { state.value.isInstalled ? URL(fileURLWithPath: "/fake/tailscale") : nil }

    func status(_ program: URL) async -> TailscaleStatus? {
        state.change { $0.looks += 1 }
        return state.value.status.flatMap { try? JSONDecoder().decode(TailscaleStatus.self, from: Data($0.utf8)) }
    }

    func services(_ program: URL) async -> TailscaleServices? {
        let state = state.value
        guard state.isReadable else { return nil }
        func session(_ ports: [Int: String]) -> TailscaleServices.Session {
            .init(TCP: Dictionary(uniqueKeysWithValues: ports.keys.map { (String($0), .init()) }),
                  Web: Dictionary(uniqueKeysWithValues: ports.map { ("test-mac.example.ts.net:\($0)", .init(Handlers: ["/": .init(Proxy: $1)])) }))
        }
        let own = state.runs.filter { !$0.run.hasEnded && state.publishes }.map { session([$0.port: $0.target]) }
        let others = session(state.others)
        return TailscaleServices(
            TCP: others.TCP, Web: others.Web,
            Foreground: Dictionary(uniqueKeysWithValues: own.enumerated().map { ("session\($0)", $1) }))
    }

    func serve(_ program: URL, port: Int, target: String) throws -> any ProgramRun {
        let run = FakeRun()
        state.change { $0.runs.append((port, target, run)) }
        return run
    }
}

@MainActor
final class PhonePublisherTests: XCTestCase {
    nonisolated static let running = #"{"BackendState":"Running","Self":{"DNSName":"test-mac.example.ts.net.","ID":"x"},"CertDomains":["test-mac.example.ts.net"],"CurrentTailnet":{"Name":"n","MagicDNSEnabled":true}}"#

    private var saved: Int?

    private func make(_ tailscale: FakeTailscale) -> PhonePublisher {
        var timing = PhonePublisher.Timing()
        timing.appear = .milliseconds(150)
        timing.poll = .milliseconds(5)
        timing.release = .milliseconds(60)
        timing.retries = [.milliseconds(20)]
        let publisher = PhonePublisher(commands: tailscale, timing: timing)
        publisher.savedPort = { [weak self] in self?.saved }
        publisher.savePort = { [weak self] in self?.saved = $0 }
        addTeardownBlock { @MainActor in publisher.stop() }
        return publisher
    }

    func testEveryStateOfTailscale() async throws {
        func status(_ state: String) -> String { Self.running.replacingOccurrences(of: #""Running""#, with: "\"\(state)\"") }
        let cases: [(String?, PhoneAddress)] = [
            (nil, .off), (status("Stopped"), .off), (status("NoState"), .off), ("{}", .off), (status("NeedsLogin"), .signedOut),
            (status("NeedsMachineAuth"), .awaitingApproval), (status("Starting"), .connecting),
            (Self.running.replacingOccurrences(of: #"["test-mac.example.ts.net"]"#, with: "null"), .needsHTTPS),
            (Self.running.replacingOccurrences(of: #"["test-mac.example.ts.net"]"#, with: #"["other.example.ts.net"]"#), .needsHTTPS),
            (Self.running.replacingOccurrences(of: "true", with: "false"), .needsHTTPS),
            (#"{"BackendState":"Running"}"#, .needsHTTPS)
        ]
        for (text, expected) in cases {
            let tailscale = FakeTailscale()
            tailscale.state.change { $0.status = text }
            let publisher = make(tailscale)
            publisher.publish(port: 5_000)
            try await waitUntil { tailscale.state.value.looks == 1 && publisher.address == expected }
            try await Task.sleep(for: .milliseconds(10))
            XCTAssertEqual(publisher.address, expected, text ?? "no answer")
            XCTAssertTrue(tailscale.state.value.runs.isEmpty, "nothing is published while something is in the way")
            publisher.stop()
        }
        let missing = FakeTailscale()
        missing.state.change { $0.isInstalled = false }
        let publisher = make(missing)
        publisher.publish(port: 5_000)
        try await waitUntil { publisher.address == .notInstalled }
    }

    func testItPublishesOnAFreePortAndKeepsIt() async throws {
        let tailscale = FakeTailscale()
        tailscale.state.change { $0.others[8_444] = "http://127.0.0.1:9" }
        let publisher = make(tailscale)
        publisher.publish(port: 5_000)
        try await waitUntil { publisher.address == .working("https://test-mac.example.ts.net:8445") }
        XCTAssertEqual(saved, 8_445)
        XCTAssertEqual(tailscale.state.value.runs.map(\.target), ["http://127.0.0.1:5000"])

        // The server started over on another port of its own.
        publisher.publish(port: 5_001)
        XCTAssertEqual(publisher.address, .connecting)
        try await waitUntil { publisher.address == .working("https://test-mac.example.ts.net:8445") }
        let runs = tailscale.state.value.runs
        XCTAssertEqual(runs.map(\.target), ["http://127.0.0.1:5000", "http://127.0.0.1:5001"])
        XCTAssertTrue(runs[0].run.hasEnded)
        XCTAssertEqual(runs[0].run.signals, ["close"], "a signal would only reach the shell")

        publisher.stop()
        try await waitUntil { runs[1].run.hasEnded }
        XCTAssertEqual(publisher.address, .connecting)
    }

    func testAPortTheUserKnowsIsNotReplacedByItself() async throws {
        let tailscale = FakeTailscale()
        tailscale.state.change { $0.others[8_446] = "http://127.0.0.1:9" }
        saved = 8_446
        let publisher = make(tailscale)
        publisher.publish(port: 5_000)
        try await waitUntil { publisher.address == .portTaken }
        XCTAssertTrue(tailscale.state.value.runs.isEmpty)
        publisher.useAnotherPort()
        try await waitUntil { publisher.address == .working("https://test-mac.example.ts.net:8444") }
        XCTAssertEqual(saved, 8_444)
    }

    func testUnreadableServicesAndAnAddressThatDoesNotAppearAreFailures() async throws {
        let unreadable = FakeTailscale()
        unreadable.state.change { $0.isReadable = false }
        let first = make(unreadable)
        first.publish(port: 5_000)
        try await waitUntil { first.address == .failed }
        XCTAssertTrue(unreadable.state.value.runs.isEmpty)

        let silent = FakeTailscale()
        silent.state.change { $0.publishes = false }
        let second = make(silent)
        second.publish(port: 5_000)
        try await waitUntil { second.address == .failed && silent.state.value.runs.first?.run.hasEnded == true }
        XCTAssertNil(saved, "a port that never worked isn't kept")
        silent.state.change { $0.publishes = true }
        try await waitUntil { second.address == .working("https://test-mac.example.ts.net:8444") }
    }

    func testItComesBackWhenTheCommandEndsOrTheAddressIsGone() async throws {
        let tailscale = FakeTailscale()
        let publisher = make(tailscale)
        var seen: [PhoneAddress] = []
        publisher.didChange = { seen.append(publisher.address) }
        let working = PhoneAddress.working("https://test-mac.example.ts.net:8444")
        publisher.publish(port: 5_000)
        try await waitUntil { publisher.address == working }
        tailscale.state.value.runs[0].run.end(1)
        try await waitUntil { tailscale.state.value.runs.count == 2 && publisher.address == working }
        XCTAssertEqual(seen, [working, .connecting, working])

        // A look finds it in place and changes nothing.
        publisher.look()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(tailscale.state.value.runs.count, 2)
        // After a wake it is gone although the command still runs.
        tailscale.state.change { $0.publishes = false }
        publisher.look()
        try await waitUntil { publisher.address != working }
        tailscale.state.change { $0.publishes = true }
        try await waitUntil { publisher.address == working }
        XCTAssertTrue(tailscale.state.value.runs[1].run.hasEnded)
    }

    func testPortsInUseAreNeverChosen() throws {
        let text = """
            {"TCP":{"443":{"HTTPS":true},"8444":{"TCPForward":"127.0.0.1:1"}},
             "Web":{"test-mac.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:3000"}}},"test-mac.example.ts.net:8447":{"Handlers":{"/":{"Path":"/x"}}}},
             "AllowFunnel":{"test-mac.example.ts.net:8446":true},
             "Foreground":{"abc":{"TCP":{"8445":{"HTTPS":true}},"Web":{"test-mac.example.ts.net:8445":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:5000"}}}}}}}
            """
        let services = try JSONDecoder().decode(TailscaleServices.self, from: Data(text.utf8))
        XCTAssertEqual(services.usedPorts, [443, 8_444, 8_445, 8_446, 8_447])
        XCTAssertEqual(services.port(saved: nil), 8_448)
        XCTAssertNil(services.port(saved: 8_446))
        XCTAssertEqual(services.port(saved: 8_450), 8_450)
        XCTAssertEqual(services.port(saved: 443), 8_448, "a port outside the range is never used")
        XCTAssertTrue(services.leads(from: "test-mac.example.ts.net", port: 8_445, to: "http://127.0.0.1:5000"))
        XCTAssertFalse(services.leads(from: "test-mac.example.ts.net", port: 8_445, to: "http://127.0.0.1:5001"))
        XCTAssertFalse(services.leads(from: "test-mac.example.ts.net", port: 443, to: "http://127.0.0.1:5000"))

        for _ in 0..<200 {
            let used = Set((0..<Int.random(in: 0...10)).map { _ in Int.random(in: 8_444...8_453) })
            let services = TailscaleServices(TCP: Dictionary(uniqueKeysWithValues: used.map { (String($0), .init()) }))
            let port = services.port(saved: nil)
            XCTAssertEqual(port == nil, used.count == 10)
            if let port { XCTAssertTrue(TailscaleServices.ports.contains(port) && !used.contains(port)) }
        }
        XCTAssertEqual(try JSONDecoder().decode(TailscaleServices.self, from: Data("{}".utf8)).usedPorts, [])
    }

    // MARK: Real programs

    /// A stand-in for the command line tool that writes down how it was started.
    private func script(_ body: String) throws -> URL {
        let file = temporaryFolder().appendingPathComponent("tailscale")
        FileManager.default.createFile(atPath: file.path, contents: Data("#!/bin/sh\n\(body)\n".utf8), attributes: [.posixPermissions: 0o755])
        return file
    }

    func testReadingLeavesOutTheOtherDevices() async throws {
        let program = try script("""
            [ "$TAILSCALE_BE_CLI" = 1 ] || exit 1
            case "$*" in
              "status --json --peers=false") echo '\(Self.running)' ;;
              "serve status --json") echo '{}' ;;
              *) exit 1 ;;
            esac
            """)
        let tailscale = Tailscale(apps: { [] }, folders: [program.deletingLastPathComponent()])
        XCTAssertEqual(tailscale.find()?.path, program.path)
        let status = await tailscale.status(program)
        XCTAssertEqual(status?.host, "test-mac.example.ts.net")
        XCTAssertNil(status?.obstacle)
        let services = await tailscale.services(program)
        XCTAssertEqual(services, TailscaleServices())
        XCTAssertEqual(Set(Tailscale.environment.keys), ["HOME", "USER", "TMPDIR", "PATH", "TAILSCALE_BE_CLI"])
        let broken = await tailscale.services(try script("echo nonsense"))
        XCTAssertNil(broken)
    }

    func testTheCommandIsServeInTheForeground() async throws {
        let seen = temporaryFolder().appendingPathComponent("seen")
        let program = try script("echo \"$*\" > '\(seen.path)'; exit 5")
        let run = try Tailscale(apps: { [] }, folders: []).serve(program, port: 8_444, target: "http://127.0.0.1:5000")
        var events: [ProgramEvent] = []
        for await event in run.events { events.append(event) }
        XCTAssertEqual(events, [.ended(5)], "its own exit code comes through")
        XCTAssertEqual(try String(contentsOf: seen, encoding: .utf8), "serve --https=8444 http://127.0.0.1:5000\n")
    }

    func testTheHeldCommandEndsWhenThePipeCloses() async throws {
        let file = temporaryFolder().appendingPathComponent("pid")
        let run = try Tailscale.hold(
            URL(fileURLWithPath: "/bin/sh"), ["-c", "echo $$ > '\(file.path)'; exec sleep 60"], environment: ["PATH": "/usr/bin:/bin"])
        var pid: pid_t = 0
        try await waitUntil {
            pid = (try? String(contentsOf: file, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
            return pid > 1
        }
        XCTAssertEqual(kill(pid, 0), 0)
        XCTAssertFalse(run.hasEnded)
        run.closeInput()
        try await waitUntil { kill(pid, 0) != 0 }
        let ended = await run.hasEnded(within: .seconds(2))
        XCTAssertTrue(ended)
    }
}
