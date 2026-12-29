import CrossBarServer
import os
import XCTest
@testable import CrossBarLink

/// A server that only exists here.
private final class StubServer: ServerRun {
    struct State {
        var hello: LinkHello?
        var sent: [LinkMessage] = []
        var isStopped = false
    }

    let events: AsyncStream<LinkEvent>
    private let report: AsyncStream<LinkEvent>.Continuation
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let failure: ServerFailure?
    private let readyPort: Int??
    /// How long `stop` takes.
    private let stopTime: Duration

    /// `ready` is the port it is ready with at once. Nil when it says nothing by itself.
    init(failure: ServerFailure? = nil, ready: Int?? = nil, stopTime: Duration = .zero) {
        (events, report) = AsyncStream.makeStream(of: LinkEvent.self)
        self.failure = failure
        readyPort = ready
        self.stopTime = stopTime
    }

    var hello: LinkHello? { state.withLock { $0.hello } }
    var sent: [LinkMessage] { state.withLock { $0.sent } }
    var isStopped: Bool { state.withLock { $0.isStopped } }

    func beginTakingOver(id: String, name: String) async throws -> String { "token" }
    func takePage(_ page: Data, firstFrom hub: String?) async throws {}
    func stopTakingOver() async throws { XCTAssertEqual(sent, [.pairCancel, .followed]) }

    func say(_ event: LinkEvent) { report.yield(event) }
    /// Ends although nobody asked it to.
    func end() { report.finish() }

    func start(_ hello: LinkHello) async throws(ServerFailure) {
        state.withLock { $0.hello = hello }
        if let failure { throw failure }
        if let readyPort { say(.ready(LinkReady(version: "1", port: readyPort))) }
    }

    func send(_ message: LinkMessage) { state.withLock { $0.sent.append(message) } }

    func stop() async {
        // Its own task, so that the wait lasts however the caller is doing.
        await Task { [stopTime] in try? await Task.sleep(for: stopTime) }.value
        state.withLock { $0.isStopped = true }
        report.finish()
    }
}

@MainActor
final class LinkServerTests: XCTestCase {
    private let hello = LinkHello(appVersion: "1", macID: UUID(), macName: "Test Mac", phone: true)

    private struct Harness {
        let server: LinkServer
        let started: Box<[StubServer]>
        let waits: Box<[Duration]>
        let logged: Box<[String]>
    }

    /// Every start gets the next of `servers`, and nothing more is started after the last.
    private func make(_ servers: [StubServer]) -> Harness {
        let started = Box<[StubServer]>([]), waits = Box<[Duration]>([]), logged = Box<[String]>([])
        let server = LinkServer(log: { line in logged.change { $0.append(line) } }, make: {
            let next = servers[started.value.count]
            started.change { $0.append(next) }
            return next
        }, pause: { time in
            waits.change { $0.append(time) }
            if started.value.count == servers.count { try? await Task.sleep(for: .seconds(60)) }
        })
        addTeardownBlock { @MainActor in server.stop() }
        return Harness(server: server, started: started, waits: waits, logged: logged)
    }

    func testItGreetsAndPassesMessagesInOrderOnceReady() async throws {
        let stub = StubServer()
        let test = make([stub])
        var events: [LinkEvent] = []
        test.server.onEvent = { events.append($0) }
        test.server.run(hello)
        try await waitUntil { stub.hello == self.hello }
        test.server.send(.pairCancel)
        XCTAssertEqual(stub.sent, [], "nothing goes out before the server is ready")

        stub.say(.ready(LinkReady(version: "1", port: 4_000)))
        try await waitUntil { test.server.ready?.port == 4_000 }
        stub.say(.devices([]))
        try await waitUntil { events.count == 2 }
        XCTAssertEqual(events.last, .devices([]))
        test.server.send(.pairCancel)
        test.server.send(.followed)
        try await test.server.stopTakingOver()
        test.server.send(.pairStart(.mac))
        XCTAssertEqual(stub.sent, [.pairCancel, .followed, .pairStart(.mac)])

        test.server.stop()
        try await waitUntil { test.server.ready == nil }
        XCTAssertTrue(stub.isStopped)
        XCTAssertNil(test.server.problem)
        test.server.send(.pairCancel)
        XCTAssertEqual(stub.sent.count, 3)
    }

    func testAFailedStartIsTriedAgainWithGrowingWaits() async throws {
        let servers = (0..<9).map { StubServer(failure: $0.isMultiple(of: 2) ? .locked : .cannotListen("in use")) }
        let test = make(servers)
        var problems: [LinkServer.Problem?] = []
        test.server.didChange = { problems.append(test.server.problem) }
        test.server.run(hello)
        try await waitUntil { test.waits.value.count == 9 }
        XCTAssertEqual(test.waits.value, [1, 2, 4, 8, 16, 30, 60, 60, 60].map { .seconds($0) })
        XCTAssertEqual(problems, [.keepsEnding], "it shows from the third failure in a row")
        XCTAssertTrue(servers.allSatisfy(\.isStopped))
        XCTAssertTrue(test.logged.value.contains { $0.contains("in use") }, "\(test.logged.value)")
    }

    func testTheCountStartsOverOnceItStarted() async throws {
        let servers = [StubServer(failure: .locked), StubServer(ready: .some(nil)), StubServer(ready: .some(nil))]
        let test = make(servers)
        test.server.run(hello)
        try await waitUntil { test.server.ready != nil }
        XCTAssertEqual(test.waits.value, [.seconds(1)])
        servers[1].end()
        try await waitUntil { test.started.value.count == 3 && test.server.ready != nil }
        XCTAssertEqual(test.waits.value, [.seconds(1), .seconds(1)])
        XCTAssertTrue(servers[1].isStopped)
        XCTAssertNil(test.server.problem)
    }

    func testSomeFailuresAreFinal() async throws {
        let cases: [(ServerFailure, LinkServer.Problem)] = [
            (.newerDatabase, .newerDatabase), (.unreadableData("broken"), .unreadableData), (.missingPage, .damaged)
        ]
        for (failure, problem) in cases {
            let test = make([StubServer(failure: failure)])
            test.server.run(hello)
            try await waitUntil { test.server.problem == problem }
            XCTAssertNil(test.server.ready)
            XCTAssertEqual(test.waits.value, [], "\(failure) is not tried again")
            XCTAssertTrue(test.started.value[0].isStopped)
        }
    }

    func testAnotherHelloStartsItOverAfterTheOldOneHasStopped() async throws {
        let first = StubServer(ready: 1, stopTime: .milliseconds(60)), second = StubServer(ready: .some(nil))
        let test = make([first, second])
        test.server.run(hello)
        try await waitUntil { test.server.ready?.port == 1 }
        var next = hello
        next.phone = false
        test.server.run(next)
        try await waitUntil { test.started.value.count == 2 }
        XCTAssertTrue(first.isStopped)
        try await waitUntil { test.server.ready != nil }
        XCTAssertEqual(second.hello?.phone, false)
        XCTAssertNil(test.server.ready?.port)
        XCTAssertEqual(test.waits.value, [])
    }

    func testClosingForQuittingSendsNothingMore() async throws {
        let stub = StubServer(ready: 1, stopTime: .seconds(1))
        let test = make([stub])
        test.server.run(hello)
        try await waitUntil { test.server.ready != nil }
        let start = ContinuousClock.now
        test.server.closeNow()
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(500))
        test.server.send(.pairCancel)
        XCTAssertEqual(stub.sent, [])
        try await waitUntil { stub.isStopped }
    }

    // MARK: Folders

    func testEachCopyHasADataFolderOfItsOwn() {
        let folder = ServerFolders.dataFolder(bundleIdentifier: "test.crossbar")
        XCTAssertEqual(folder.path, URL.applicationSupportDirectory.path + "/test.crossbar/Server")
    }

    func testThePageIsFoundInTheAppOrInTheCheckout() throws {
        let folder = temporaryFolder().resolvingSymlinksInPath()
        func add(_ path: String) throws -> URL {
            let url = folder.appendingPathComponent(path, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        let resources = try add("checkout/dist/CrossBar.app/Contents/Resources")
        let program = try add("checkout/dist/CrossBar.app/Contents/MacOS").appendingPathComponent("CrossBar")
        func found() -> String? { ServerFolders.page(resources: resources, program: program)?.standardizedFileURL.path }
        XCTAssertNil(found())
        let built = try add("checkout/web/dist")
        XCTAssertEqual(found(), built.standardizedFileURL.path)
        let bundled = try add("checkout/dist/CrossBar.app/Contents/Resources/Page")
        XCTAssertEqual(found(), bundled.standardizedFileURL.path)
    }

    // MARK: Real programs

    private func shell(_ script: String) throws -> PipedProgram {
        try PipedProgram(URL(fileURLWithPath: "/bin/sh"), ["-c", script], environment: ["PATH": "/usr/bin:/bin"])
    }

    private func all(_ run: PipedProgram) async -> [ProgramEvent] {
        var events: [ProgramEvent] = []
        for await event in run.events { events.append(event) }
        return events
    }

    func testARealProgramEndsWithItsInput() async throws {
        let run = try shell("echo much; echo noted >&2; while read -r line; do :; done; exit 7")
        XCTAssertFalse(run.hasEnded)
        run.closeInput()
        run.closeInput()
        let events = await all(run)
        XCTAssertEqual(events, [.ended(7)])
        XCTAssertTrue(run.hasEnded)
    }

    func testASignalIsANegativeStatus() async throws {
        let run = try shell("kill -9 $$")
        let events = await all(run)
        XCTAssertEqual(events, [.ended(-9)])
    }
}
