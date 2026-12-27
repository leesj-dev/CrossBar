import XCTest
@testable import CrossBarLink

@MainActor
final class LinkServerTests: XCTestCase {
    private let hello = LinkHello(appVersion: "1", macID: UUID(), macName: "Test Mac", phone: true)

    private func program(_ file: URL? = URL(fileURLWithPath: "/fake")) -> ServerProgram {
        ServerProgram(locate: { file }, dataFolder: URL(fileURLWithPath: "/fake-data"))
    }

    private struct Harness {
        let server: LinkServer
        let runs: Box<[FakeRun]>
        let waits: Box<[Duration]>
    }

    /// Every start gets the next of `runs`, and nothing more is started after the last.
    private func make(_ runs: [FakeRun], ready: Duration = .seconds(5), steady: Duration = .seconds(60)) -> Harness {
        var timing = LinkServer.Timing()
        timing.ready = ready
        timing.steady = steady
        timing.end = .milliseconds(60)
        timing.terminate = .milliseconds(60)
        let started = Box<[FakeRun]>([]), waits = Box<[Duration]>([])
        let server = LinkServer(program: program(), timing: timing, start: { _ in
            let run = runs[started.value.count]
            started.change { $0.append(run) }
            return run
        }, pause: { time in
            waits.change { $0.append(time) }
            if started.value.count == runs.count { try? await Task.sleep(for: .seconds(60)) }
        })
        addTeardownBlock { @MainActor in server.stop() }
        return Harness(server: server, runs: started, waits: waits)
    }

    func testItGreetsAndPassesMessagesOnceReady() async throws {
        let run = FakeRun()
        let test = make([run])
        var events: [LinkEvent] = []
        test.server.onEvent = { events.append($0) }
        test.server.run(hello)
        try await waitUntil { run.types == ["hello"] }
        test.server.send(.pairCancel)
        XCTAssertEqual(run.types, ["hello"], "nothing goes out before the server is ready")

        run.sayReady(port: 4_000)
        try await waitUntil { test.server.ready?.port == 4_000 }
        run.say("not JSON")
        run.say(#"{"type":"unknown"}"#)
        run.say(#"{"type":"devices","devices":[]}"#)
        try await waitUntil { events.count == 2 }
        XCTAssertEqual(events.last, .devices([]))
        test.server.send(.pairCancel)
        XCTAssertEqual(run.types, ["hello", "pair_cancel"])

        test.server.stop()
        try await waitUntil { test.server.ready == nil }
        XCTAssertEqual(run.signals, ["close"])
        XCTAssertNil(test.server.problem)
    }

    func testItIsStartedAgainWithGrowingWaits() async throws {
        let runs = (0..<9).map { _ in FakeRun { run, _ in run.end(1) } }
        let test = make(runs)
        var problems: [LinkServer.Problem?] = []
        test.server.didChange = { problems.append(test.server.problem) }
        test.server.run(hello)
        try await waitUntil { test.waits.value.count == 9 }
        XCTAssertEqual(test.waits.value, [1, 2, 4, 8, 16, 30, 60, 60, 60].map { .seconds($0) })
        XCTAssertEqual(problems, [.keepsEnding], "it shows from the third failure in a row")
    }

    func testTheCountStartsOverAfterItRanForAWhile() async throws {
        let runs = (0..<4).map { _ in FakeRun.ready() }
        let test = make(runs, steady: .zero)
        test.server.run(hello)
        for index in runs.indices {
            try await waitUntil { test.runs.value.count == index + 1 && test.server.ready != nil }
            runs[index].end(-9)
            try await waitUntil { test.waits.value.count == index + 1 }
        }
        XCTAssertEqual(test.waits.value, Array(repeating: .seconds(1), count: 4))
        XCTAssertNil(test.server.problem)
    }

    func testSomeEndsAreFinal() async throws {
        for (status, problem) in [(10, LinkServer.Problem.newerDatabase), (11, .unreadableData), (13, .damaged)] {
            let test = make([FakeRun { run, _ in run.end(Int32(status)) }])
            test.server.run(hello)
            try await waitUntil { test.server.problem == problem }
            XCTAssertEqual(test.waits.value, [], "exit \(status) is not tried again")
        }
        let missing = LinkServer(program: program(nil), start: { _ in FakeRun() })
        missing.run(hello)
        try await waitUntil { missing.problem == .damaged }
    }

    func testAnotherServersLockIsTriedAgain() async throws {
        let test = make([FakeRun { run, _ in run.end(12) }, .ready()])
        test.server.run(hello)
        try await waitUntil { test.server.ready != nil }
        XCTAssertEqual(test.waits.value, [.seconds(1)])
    }

    func testAServerThatNeverGetsReadyIsEnded() async throws {
        let silent = FakeRun(isStubborn: true)
        let test = make([silent, .ready()], ready: .milliseconds(30))
        test.server.run(hello)
        try await waitUntil { test.server.ready != nil }
        XCTAssertEqual(silent.signals, ["close", "terminate", "kill"])
    }

    func testAnotherHelloStartsItOverAfterTheOldOneHasEnded() async throws {
        let first = FakeRun.ready(port: 1), second = FakeRun.ready()
        let test = make([first, second])
        test.server.run(hello)
        try await waitUntil { test.server.ready?.port == 1 }
        var next = hello
        next.phone = false
        test.server.run(next)
        try await waitUntil { test.runs.value.count == 2 && test.server.ready != nil }
        XCTAssertTrue(first.hasEnded)
        XCTAssertEqual(second.sent.first?["phone"] as? Bool, false)
        XCTAssertNil(test.server.ready?.port)
        XCTAssertEqual(test.waits.value, [])
    }

    // MARK: Real programs

    private func shell(_ script: String, readsOutput: Bool = true) throws -> PipedProgram {
        try PipedProgram(URL(fileURLWithPath: "/bin/sh"), ["-c", script], environment: ["PATH": "/usr/bin:/bin"], readsOutput: readsOutput)
    }

    private func all(_ run: PipedProgram) async -> [ProgramEvent] {
        var events: [ProgramEvent] = []
        for await event in run.events { events.append(event) }
        return events
    }

    func testARealProgramAnswersAndEndsWithItsInput() async throws {
        let run = try shell("while read -r line; do echo \"got $line\"; echo noted >&2; done; echo bye; exit 7")
        run.send(Data("one\n".utf8))
        run.send(Data("two\n".utf8))
        run.closeInput()
        let events = await all(run)
        XCTAssertEqual(events.filter { if case .line = $0 { true } else { false } }, ["got one", "got two", "bye"].map { .line(Data($0.utf8)) })
        XCTAssertEqual(events.filter { $0 == .log("noted") }.count, 2)
        XCTAssertEqual(events.last, .ended(7))
        XCTAssertTrue(run.hasEnded)
    }

    func testWritingToAProgramThatHasDiedDoesNoHarm() async throws {
        let run = try shell("exit 3")
        let events = await all(run)
        XCTAssertEqual(events, [.ended(3)])
        for _ in 0..<20 { run.send(Data(repeating: 0x61, count: 100_000)) }
        run.closeInput()
        run.terminate()
        run.kill()
    }

    func testASignalIsANegativeStatus() async throws {
        let run = try shell("kill -9 $$")
        let events = await all(run)
        XCTAssertEqual(events, [.ended(-9)])
    }

    func testAProgramThatDoesNotReadHoldsNobodyUp() async throws {
        let run = try shell("exec sleep 30")
        let start = ContinuousClock.now
        for _ in 0..<20 { run.send(Data(repeating: 0x61, count: 100_000)) }
        run.closeInput()
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(500))
        run.kill()
        let events = await all(run)
        XCTAssertEqual(events, [.ended(-9)])
    }

    func testItGetsOnlyTheEnvironmentItNeeds() {
        XCTAssertEqual(Set(ServerProgram.environment.keys), ["HOME", "TMPDIR", "PATH", "LANG"])
    }

    func testTheProgramIsFoundBesideTheAppInItsHelpersOrInTheCheckout() throws {
        let folder = temporaryFolder().resolvingSymlinksInPath()
        func add(_ path: String) throws -> URL {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o755])
            return url
        }
        let app = try add("checkout/dist/CrossBar.app/Contents/MacOS/CrossBar")
        func found(_ environment: [String: String] = [:]) -> String? {
            ServerProgram.locate(environment: environment, program: app)?.standardizedFileURL.path
        }
        XCTAssertNil(found())
        let built = try add("checkout/server/target/release/crossbar-server")
        XCTAssertEqual(found(), built.path)
        let helper = try add("checkout/dist/CrossBar.app/Contents/Helpers/crossbar-server")
        XCTAssertEqual(found(), helper.path)
        let beside = try add("checkout/dist/CrossBar.app/Contents/MacOS/crossbar-server")
        XCTAssertEqual(found(), beside.path)
        let named = try add("elsewhere/server")
        XCTAssertEqual(found(["CROSSBAR_SERVER": named.path]), named.path)
    }
}
