import os
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit
@testable import CrossBarLink

private final class MovingMac: MacTransport {
    enum Answer { case agree, refuse, loseOnce, silent }
    let main = FakeMainMac()
    let answer: Answer
    let offers = OSAllocatedUnfairLock(initialState: 0)
    let moved = OSAllocatedUnfairLock<String?>(initialState: nil)
    let expired = OSAllocatedUnfairLock(initialState: false)
    let unreadable = OSAllocatedUnfairLock(initialState: false)
    let isGone = OSAllocatedUnfairLock(initialState: false)

    init(_ answer: Answer) { self.answer = answer }

    func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        let path = request.url!.path()
        if isGone.withLock({ $0 }) { throw URLError(.cannotConnectToHost) }
        if path.hasSuffix("/archive") {
            if unreadable.withLock({ $0 }) { return (200, Data("{}".utf8)) }
            let phone = !request.url!.absoluteString.contains("since=")
            return (200, Data(#"{"phone":\#(phone),"macs":[],"samples":[],"usage":[],"next":null}"#.utf8))
        }
        if path.hasSuffix("/hand-over") {
            let count = offers.withLock { $0 += 1; return $0 }
            if answer == .refuse { return (409, Data(#"{"code":"not_moving","error":"Expired."}"#.utf8)) }
            if answer == .silent || (answer == .loseOnce && count == 1) { throw URLError(.timedOut) }
            return (200, Data("{}".utf8))
        }
        if path.hasSuffix("/updates"), let id = moved.withLock({ $0 }) {
            let hub = #"{"id":"\#(id)","name":"Book","origin":"https://book.example.ts.net:8443"}"#
            return (410, Data(#"{"code":"moved","error":"Moved.","hub":\#(hub)}"#.utf8))
        }
        if path.hasSuffix("/updates"), answer == .silent {
            try await Task.sleep(for: .milliseconds(10))
            let problem = expired.withLock { $0 } ? #","problem":"Expired.""# : ""
            let move = #"{"id":"move","to":"book"\#(problem)}"#
            let body = #"{"version":"v2","wants_state":false,"macs":[],"move":\#(move),"changes":[],"requests":[],"usage":"","take_over":false}"#
            return (200, Data(body.utf8))
        }
        return try await main.send(request)
    }
}

@MainActor
final class HubMoveTests: XCTestCase {
    private let book = UUID()
    private let servers = FakeServers()
    private let origin = "https://test-mac.example.ts.net:8443"

    private func make(_ storage: MainMacStorage, _ transport: any MacTransport) -> LinkStore {
        let store = servers.store(storage.defaults, storage: storage, transport: transport)
        addTeardownBlock { @MainActor in store.stop() }
        store.takeOverTiming = .init(ready: .seconds(2), address: .seconds(2),
                                     answer: .seconds(1), retry: .milliseconds(10), poll: .milliseconds(5))
        store.start(macID: book)
        return store
    }

    private func begin(_ transport: MovingMac, storage: MainMacStorage? = nil) async throws -> (LinkStore, FakeServer) {
        let store = make(storage ?? .memory(isolatedDefaults()), transport)
        store.addMac()
        store.typedLink = "\(origin)/#7K3M-Q9TD"
        await store.connect()
        try await waitUntil { store.mainMacStatus == .connected }
        store.takeOver(LinkHubMove(id: "move", to: store.ownID!))
        try await waitUntil { self.servers.current?.progress.starts == 1 }
        let server = try XCTUnwrap(servers.current)
        server.proceed()
        try await waitUntil { server.progress.pages.count == 1 }
        return (store, server)
    }

    private func agree(_ server: FakeServer) async throws {
        server.proceed()
        try await waitUntil { server.progress.pages.count == 2 }
    }

    func testRefusalKeepsOldHubAndSettings() async throws {
        let storage = MainMacStorage.memory(isolatedDefaults())
        storage.defaults.set(true, forKey: LinkStore.historyKey)
        let (store, server) = try await begin(MovingMac(.refuse), storage: storage)
        let previous = store.hubID
        server.proceed()
        try await waitUntil { store.takeover.task == nil }
        try await waitUntil { server.progress.stops == 1 }
        try await waitUntil { server.hasEnded }
        XCTAssertEqual(store.mainMacStatus, .connected)
        XCTAssertEqual(store.hubID, previous)
        XCTAssertEqual(storage.saved?.id.uuidString.lowercased(), previous)
        XCTAssertFalse(store.servesPhone)
        XCTAssertFalse(store.servesMacs)
        XCTAssertFalse(store.forwards)
        XCTAssertTrue(store.recordsHistory)
        try await waitUntil { self.servers.current !== server && store.isReady }
    }

    func testDisconnectCancelsTheFirstCopy() async throws {
        let transport = MovingMac(.agree)
        let (store, server) = try await begin(transport)
        store.disconnect()
        try await waitUntil { server.progress.stops == 1 }
        XCTAssertNil(store.takeover.task)
        try await waitUntil { server.hasEnded }
        XCTAssertNil(store.mainMacName)
        XCTAssertFalse(store.servesMacs)
        XCTAssertFalse(store.servesPhone)
        try await waitUntil { transport.main.requests.contains { $0.hasPrefix("DELETE") } }
        XCTAssertEqual(transport.offers.withLock { $0 }, 0)
    }

    func testDisconnectWhileWaitingForTheHubToken() async throws {
        let store = make(.memory(isolatedDefaults()), MovingMac(.agree))
        store.typedLink = "\(origin)/#7K3M-Q9TD"
        await store.connect()
        store.takeOver(LinkHubMove(id: "move", to: store.ownID!))
        try await waitUntil { self.servers.current?.progress.starts == 1 }
        let server = try XCTUnwrap(servers.current)
        store.disconnect()
        try await waitUntil { server.progress.stops == 1 }
        try await waitUntil { server.hasEnded }
        XCTAssertNil(store.mainMac)
    }

    func testDisconnectCannotInterruptTheLastCopy() async throws {
        let (store, server) = try await begin(MovingMac(.agree))
        try await agree(server)
        store.receive(.sessionsWanted(300))
        XCTAssertEqual(store.sessionsWanted, LinkSession.first)
        store.disconnect()
        XCTAssertNotNil(store.mainMac)
        server.proceed()
        await store.takeover.task?.value
        XCTAssertNil(store.takeover.task)
        XCTAssertTrue(store.servesMacs)
        XCTAssertEqual(store.sessionsWanted, 300)
    }

    func testUnreadableLastCopyStillFinishesAsHub() async throws {
        let transport = MovingMac(.agree)
        let (store, server) = try await begin(transport)
        store.takeOverTiming.answer = .milliseconds(50)
        transport.unreadable.withLock { $0 = true }
        server.proceed()
        try await waitUntil { store.servesMacs }
        XCTAssertTrue(store.servesPhone)
        XCTAssertEqual(server.progress.stops, 0)
        XCTAssertEqual(server.progress.pages.count, 1)
    }

    func testLostAnswerAndCancellingAnotherInvitation() async throws {
        let transport = MovingMac(.loseOnce)
        let (store, server) = try await begin(transport)
        try await agree(server)
        server.proceed()
        await store.takeover.task?.value
        XCTAssertEqual(transport.offers.withLock { $0 }, 2)
        XCTAssertTrue(store.servesMacs)
        XCTAssertTrue(store.servesPhone)
        store.addMac()
        store.cancelAddingMac()
        XCTAssertTrue(store.servesMacs)
    }

    func testLostAnswerOnlyDropsCopiedMacsOnceTheMoveExpired() async throws {
        let transport = MovingMac(.silent)
        let (store, server) = try await begin(transport)
        store.takeOverTiming.answer = .milliseconds(50)
        server.proceed()
        await store.takeover.task?.value
        try await waitUntil { store.mainMacStatus == .connected }
        store.disconnect()
        XCTAssertNotNil(store.mainMac)
        XCTAssertEqual(server.progress.stops, 0)
        transport.expired.withLock { $0 = true }
        try await waitUntil { store.hubMove?.problem != nil }
        try await waitUntil { self.servers.all.contains { $0.progress.stops > 0 } }
        try await waitUntil { server.hasEnded }
        XCTAssertFalse(store.servesMacs)
    }

    func testLostAnswerFollowedByConfirmationFinishesAsHub() async throws {
        let transport = MovingMac(.silent)
        let (store, server) = try await begin(transport)
        store.takeOverTiming.answer = .milliseconds(100)
        server.proceed()
        await store.takeover.task?.value
        XCTAssertEqual(server.progress.stops, 0)
        let id = book.uuidString.lowercased()
        transport.moved.withLock { $0 = id }
        // The same server, which knows what the first copy brought.
        try await waitUntil { server.progress.pages.count == 2 }
        XCTAssertTrue(servers.current === server)
        server.proceed()
        await store.takeover.task?.value
        XCTAssertTrue(store.servesMacs)
        XCTAssertTrue(store.servesPhone)
        XCTAssertNil(store.mainMac)
    }

    func testRestartUsesDashboardSettingFromBeforeAgreement() async throws {
        let storage = MainMacStorage.memory(isolatedDefaults())
        let transport = MovingMac(.agree)
        let (store, server) = try await begin(transport, storage: storage)
        try await agree(server)
        store.stop()
        let id = book.uuidString.lowercased()
        transport.moved.withLock { $0 = id }
        let next = make(storage, transport)
        try await waitUntil { self.servers.current !== server && self.servers.current?.progress.pages.count == 1 }
        servers.current?.proceed()
        await next.takeover.task?.value
        XCTAssertTrue(next.servesMacs)
        XCTAssertTrue(next.servesPhone)
        XCTAssertTrue(storage.defaults.bool(forKey: LinkStore.phoneKey))
        XCTAssertNil(next.mainMac)
    }

    func testOldHubFollowsTheNewHubAndAcknowledgesIt() async throws {
        let storage = MainMacStorage.memory(isolatedDefaults())
        let store = make(storage, FakeMainMac())
        store.servesPhone = true
        store.servesMacs = true
        try await waitUntil { store.isReady }
        let server = try XCTUnwrap(servers.current)
        let new = MainMac(origin: origin, id: UUID().uuidString.lowercased(), name: "Book", token: FakeMainMac.token)
        store.handedOver(to: new)
        XCTAssertTrue(store.forwards)
        XCTAssertFalse(store.servesPhone)
        XCTAssertFalse(store.servesMacs)
        XCTAssertEqual(store.hubID, new.id)
        XCTAssertNotNil(server.last("followed"))
        try await waitUntil { store.mainMacStatus == .connected }
    }

    func testMissingTokenStillLetsTheUserReconnect() async throws {
        let storage = MainMacStorage(defaults: isolatedDefaults(), load: { _ in
            XCTAssertFalse(Thread.isMainThread)
            return nil
        }, save: { _, _ in }, delete: { _ in })
        try storage.write(MainMac(origin: origin, id: UUID().uuidString, name: "Mini", token: "missing"))
        let store = make(storage, FakeMainMac())
        try await waitUntil { store.mainMacStatus == .removed }
        store.disconnect()
        XCTAssertNil(storage.saved)
    }

    func testReadErrorRetriesWithoutSendingAnEmptyTokenOrDeletingIt() async throws {
        let defaults = isolatedDefaults()
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let storage = MainMacStorage(defaults: defaults, load: { _ in
            XCTAssertFalse(Thread.isMainThread)
            if attempts.withLock({ $0 += 1; return $0 }) == 1 { throw URLError(.cannotOpenFile) }
            return Data(FakeMainMac.token.utf8)
        }, save: { _, _ in }, delete: { _ in XCTFail("Deleted the token") })
        try storage.write(MainMac(origin: origin, id: UUID().uuidString, name: "Mini", token: FakeMainMac.token))
        let main = FakeMainMac()
        let store = make(storage, main)
        try await waitUntil { attempts.withLock { $0 } > 0 }
        XCTAssertNotEqual(store.mainMacStatus, .removed)
        XCTAssertTrue(main.requests.isEmpty)
        store.addMac()
        XCTAssertFalse(store.isAddingMac)
        XCTAssertNotNil(defaults.data(forKey: MainMacStorage.key))
        try await waitUntil(timeout: .seconds(4)) { store.mainMacStatus == .connected }
        XCTAssertEqual(attempts.withLock { $0 }, 2)
    }

    func testTheUserCanDisconnectWithoutReadingTheToken() async throws {
        let storage = MainMacStorage(
            defaults: isolatedDefaults(), load: { _ in throw URLError(.cannotOpenFile) }, save: { _, _ in }, delete: { _ in })
        try storage.write(MainMac(origin: origin, id: UUID().uuidString, name: "Mini", token: FakeMainMac.token))
        let store = make(storage, FakeMainMac())
        XCTAssertEqual(store.mainMacName, "Mini")
        XCTAssertFalse(store.canDisconnect, "the hub would keep this Mac")
        try await waitUntil { store.canDisconnect }
        store.disconnect()
        try await waitUntil { store.mainMacName == nil }
        XCTAssertNil(store.mainMacName)
        XCTAssertNil(store.hubID)
        XCTAssertNil(storage.saved)
    }

    func testDisconnectReadsTheTokenOnceMoreToLeave() async throws {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let storage = MainMacStorage(defaults: isolatedDefaults(), load: { _ in
            XCTAssertFalse(Thread.isMainThread)
            if reads.withLock({ $0 += 1; return $0 }) == 1 { throw URLError(.cannotOpenFile) }
            return Data(FakeMainMac.token.utf8)
        }, save: { _, _ in }, delete: { _ in })
        try storage.write(MainMac(origin: origin, id: UUID().uuidString, name: "Mini", token: FakeMainMac.token))
        let main = FakeMainMac()
        let store = make(storage, main)
        try await waitUntil { store.canDisconnect }
        store.disconnect()
        try await waitUntil { main.requests.contains("DELETE /api/v1/mac") }
        XCTAssertEqual(reads.withLock { $0 }, 2)
        XCTAssertNil(storage.saved)
    }

    func testDiscardRetriesAndTryNowDoesNotWait() async throws {
        for tryNow in [true, false] {
            let (store, server) = try await begin(MovingMac(.refuse))
            server.move.withLock { $0.failures = 1 }
            if tryNow { store.takeOverTiming.retry = .seconds(60) }
            server.proceed()
            try await waitUntil { server.progress.stops > 0 }
            if tryNow {
                try await waitUntil { store.problem == .keepsEnding }
                store.tryServerNow()
            }
            try await waitUntil { server.hasEnded }
            XCTAssertEqual(server.progress.stops, 2)
            XCTAssertEqual(store.takeover.phase, .idle)
            XCTAssertNil(store.problem)
            XCTAssertTrue(store.canDisconnect)
            store.stop()
        }
    }

    func testAnotherOfferCannotReplaceALostAnswer() async throws {
        let transport = MovingMac(.silent)
        let (store, server) = try await begin(transport)
        store.takeOverTiming.answer = .milliseconds(50)
        server.proceed()
        await store.takeover.task?.value
        store.takeOver(LinkHubMove(id: "again", to: store.ownID!))
        let id = book.uuidString.lowercased()
        transport.moved.withLock { $0 = id }
        try await waitUntil { server.progress.pages.count == 2 }
        XCTAssertEqual(server.progress.starts, 1)
        XCTAssertEqual(server.progress.pages, [store.hubID, store.hubID])
        server.proceed()
        try await waitUntil { store.servesMacs }
        XCTAssertNil(store.mainMac)
    }

    func testOnlineOnceEndsTheWaitEvenIfTheMacSleeps() async throws {
        let transport = MovingMac(.silent)
        let (store, server) = try await begin(transport)
        store.takeOverTiming.answer = .seconds(60)
        store.takeOverTiming.retry = .seconds(30)
        server.proceed()
        try await waitUntil { transport.offers.withLock { $0 } == 1 }
        let mac = LinkMac(id: "studio", name: "Studio", isOnline: true, lastSeenAt: nil, apps: [], busy: nil, names: [:])
        store.receive(.macs(LinkMacs(macs: [mac])))
        store.receive(.macs(LinkMacs()))
        store.disconnect()
        try await waitUntil { server.progress.pages.count == 2 }
        XCTAssertEqual(server.progress.stops, 0)
        server.proceed()
        try await waitUntil { store.servesMacs }
        XCTAssertTrue(servers.current === server)
        XCTAssertEqual(transport.offers.withLock { $0 }, 1)
    }

    func testOtherMacsArrivingShowThatTheHubAgreed() async throws {
        let transport = MovingMac(.silent)
        let storage = MainMacStorage.memory(isolatedDefaults())
        let (store, server) = try await begin(transport, storage: storage)
        store.takeOverTiming.answer = .milliseconds(50)
        server.proceed()
        await store.takeover.task?.value
        XCTAssertFalse(store.servesMacs)
        server.say(#"{"type":"macs","macs":[{"id":"\#(UUID().uuidString.lowercased())","name":"Studio","online":true,"apps":[],"names":{}}],"changes":[]}"#)
        try await waitUntil { server.progress.pages.count == 2 }
        XCTAssertEqual(server.progress.stops, 0)
        server.proceed()
        try await waitUntil { store.takeover.task == nil }
        XCTAssertTrue(store.servesMacs)
        XCTAssertNil(store.mainMacName)
        XCTAssertNil(storage.saved)
    }

    /// A Mac that slept since this one was the hub before still comes here, whatever the hub decided.
    func testAMacThatFindsAnEarlierHubDoesNotShowThatTheHubAgreed() async throws {
        let transport = MovingMac(.silent)
        let (store, server) = try await begin(transport)
        store.adopt(phone: false, macs: false, forwards: true)
        store.takeOverTiming.answer = .seconds(60)
        store.takeOverTiming.retry = .seconds(30)
        server.proceed()
        try await waitUntil { transport.offers.withLock { $0 } == 1 }
        let mac = LinkMac(id: "studio", name: "Studio", isOnline: true, lastSeenAt: nil, apps: [], busy: nil, names: [:])
        store.receive(.macs(LinkMacs(macs: [mac])))
        guard case .offering = store.takeover.phase else { return XCTFail("\(store.takeover.phase)") }
        XCTAssertEqual(server.progress.pages.count, 1)
    }

    func testThatTheHubAgreedIsKnownAfterARestart() async throws {
        let transport = MovingMac(.silent)
        let storage = MainMacStorage.memory(isolatedDefaults())
        let (store, server) = try await begin(transport, storage: storage)
        store.takeOverTiming.answer = .milliseconds(50)
        server.proceed()
        await store.takeover.task?.value
        let mac = LinkMac(id: "studio", name: "Studio", isOnline: true, lastSeenAt: nil, apps: [], busy: nil, names: [:])
        store.receive(.macs(LinkMacs(macs: [mac])))
        try await waitUntil { server.progress.pages.count == 2 }
        store.stop()
        transport.isGone.withLock { $0 = true }

        let next = make(storage, transport)
        try await waitUntil { next.servesMacs }
        XCTAssertNil(next.mainMac)
        XCTAssertNil(storage.saved)
        XCTAssertEqual(servers.current?.progress.stops, 0)
    }

    /// The other Macs are sent here already, so disconnecting must not drop what they come for.
    func testDisconnectingFromAHubThatAgreedMakesThisMacTheHubWithoutItsToken() async throws {
        let transport = MovingMac(.silent)
        let isLocked = OSAllocatedUnfairLock(initialState: false)
        let memory = MainMacStorage.memory(isolatedDefaults())
        let storage = MainMacStorage(defaults: memory.defaults, load: { [load = memory.load] id in
            if isLocked.withLock({ $0 }) { throw URLError(.cannotOpenFile) }
            return try load(id)
        }, save: memory.save, delete: memory.delete)
        let (store, server) = try await begin(transport, storage: storage)
        store.takeOverTiming.answer = .milliseconds(50)
        server.proceed()
        await store.takeover.task?.value
        let mac = LinkMac(id: "studio", name: "Studio", isOnline: true, lastSeenAt: nil, apps: [], busy: nil, names: [:])
        store.receive(.macs(LinkMacs(macs: [mac])))
        try await waitUntil { server.progress.pages.count == 2 }
        store.stop()
        isLocked.withLock { $0 = true }

        let next = make(storage, transport)
        try await waitUntil { next.canDisconnect }
        next.disconnect()
        try await waitUntil { next.servesMacs }
        XCTAssertNil(next.hubID.flatMap { $0 == next.ownID ? nil : $0 })
        XCTAssertNil(storage.saved)
        try await waitUntil { self.servers.current !== server && next.isReady }
        XCTAssertEqual(servers.current?.progress.stops, 0)
        XCTAssertNil(storage.defaults.object(forKey: "crossbar.link.unfinishedTakeover"))
    }

    /// The Macs that came here can choose yet another hub before the last copy has ended.
    func testMovingOnDuringTheLastCopyEndsTheFirstMove() async throws {
        let (store, server) = try await begin(MovingMac(.agree))
        try await agree(server)
        XCTAssertEqual(store.takeover.phase, .finishing)
        store.handedOver(to: MainMac(origin: origin, id: UUID().uuidString.lowercased(), name: "Studio", token: FakeMainMac.token))
        XCTAssertEqual(store.takeover.phase, .idle)
        XCTAssertTrue(store.forwards)
        XCTAssertFalse(store.servesMacs)
        XCTAssertEqual(store.mainMacName, "Studio")
        server.proceed()
        try await waitUntil { store.mainMacStatus == .connected }
        XCTAssertFalse(store.servesMacs)
        XCTAssertNil(store.takeover.unfinished)
    }

    /// The hub before this one still waits for this Mac to leave it, and it can be the next hub itself.
    func testMovingOnDuringTheLastCopyLeavesTheHubBefore() async throws {
        for goesBack in [false, true] {
            let storage = MainMacStorage.memory(isolatedDefaults())
            let transport = MovingMac(.agree)
            let (store, server) = try await begin(transport, storage: storage)
            let first = try XCTUnwrap(store.mainMac?.main.id)
            try await agree(server)
            let next = MainMac(
                origin: "https://next.example.ts.net:8443", id: goesBack ? first : UUID().uuidString.lowercased(), name: "Studio", token: "new")
            store.handedOver(to: next)
            XCTAssertEqual(store.takeover.phase, .idle)
            XCTAssertEqual(store.mainMac?.main.origin, next.origin)
            XCTAssertEqual(storage.saved?.id.uuidString.lowercased(), next.id)
            XCTAssertEqual(store.leaving?.main.id, goesBack ? nil : first)
            server.proceed()
            XCTAssertFalse(store.servesMacs)
        }
    }

    /// With the token readable again, nothing is missing for the last copy.
    func testDisconnectingFromAHubThatAgreedStillTakesTheLastCopy() async throws {
        let transport = MovingMac(.silent)
        let failures = OSAllocatedUnfairLock(initialState: 0)
        let memory = MainMacStorage.memory(isolatedDefaults())
        let storage = MainMacStorage(defaults: memory.defaults, load: { [load = memory.load] id in
            if failures.withLock({ $0 -= 1; return $0 >= 0 }) { throw URLError(.cannotOpenFile) }
            return try load(id)
        }, save: memory.save, delete: memory.delete)
        let (store, server) = try await begin(transport, storage: storage)
        store.takeOverTiming.answer = .milliseconds(50)
        server.proceed()
        await store.takeover.task?.value
        let mac = LinkMac(id: "studio", name: "Studio", isOnline: true, lastSeenAt: nil, apps: [], busy: nil, names: [:])
        store.receive(.macs(LinkMacs(macs: [mac])))
        try await waitUntil { server.progress.pages.count == 2 }
        store.stop()
        failures.withLock { $0 = 1 }

        let next = make(storage, transport)
        try await waitUntil { next.canDisconnect }
        next.disconnect()
        try await waitUntil { self.servers.current !== server && self.servers.current?.progress.pages.count == 1 }
        XCTAssertFalse(next.servesMacs, "the last copy isn't in yet")
        servers.current?.proceed()
        try await waitUntil { next.servesMacs }
        XCTAssertNil(storage.saved)
    }

    func testAnUnfinishedCopyIsDroppedAfterARestart() async throws {
        let storage = MainMacStorage.memory(isolatedDefaults())
        let transport = MovingMac(.agree)
        let (store, server) = try await begin(transport, storage: storage)
        store.stop()
        let next = make(storage, transport)
        try await waitUntil { self.servers.current !== server && self.servers.current?.progress.stops == 1 }
        try await waitUntil { next.takeover.phase == .idle && next.mainMacStatus == .connected }
        XCTAssertFalse(next.servesMacs)

        next.stop()
        let last = make(storage, transport)
        XCTAssertEqual(last.takeover.phase, .idle)
    }

    func testAnOfferWhileACopyIsDroppedIsTakenUpAfterwards() async throws {
        let (store, server) = try await begin(MovingMac(.refuse))
        server.move.withLock { $0.failures = 1 }
        store.takeOverTiming.retry = .seconds(60)
        server.proceed()
        try await waitUntil { store.problem == .keepsEnding }
        store.takeOver(LinkHubMove(id: "again", to: store.ownID!))
        XCTAssertEqual(store.takeover.phase, .discarding)
        store.tryServerNow()
        try await waitUntil { self.servers.current?.progress.starts == (self.servers.current === server ? 2 : 1) }
        XCTAssertEqual(store.takeover.id, "again")
    }

    func testAHubThatIsGoneDoesNotKeepThisMac() async throws {
        let transport = MovingMac(.silent)
        let storage = MainMacStorage.memory(isolatedDefaults())
        let (store, server) = try await begin(transport, storage: storage)
        store.takeOverTiming.answer = .milliseconds(50)
        transport.isGone.withLock { $0 = true }
        server.proceed()
        await store.takeover.task?.value
        try await waitUntil { store.mainMacStatus == .unreachable }
        XCTAssertTrue(store.canDisconnect)
        store.disconnect()
        try await waitUntil { server.progress.stops == 1 }
        try await waitUntil { server.hasEnded }
        XCTAssertNil(store.mainMacName)
        XCTAssertNil(storage.saved)
        XCTAssertFalse(store.servesMacs)
        XCTAssertNil(storage.defaults.object(forKey: "crossbar.link.takeoverPhone"))
    }
}
