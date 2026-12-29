import CrossBarSeats
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit
@testable import CrossBarLink

@MainActor
final class LinkStoreTests: XCTestCase {
    private let origin = "https://test-mac.example.ts.net:8443"
    private let iPhone = #"{"id":"d1","name":"iPhone","can_change":false,"created_at":1798340000,"last_seen_at":1798340400}"#

    private func make() -> (store: LinkStore, servers: FakeServers, defaults: UserDefaults) {
        let defaults = isolatedDefaults(), servers = FakeServers()
        let store = servers.store(defaults)
        addTeardownBlock { @MainActor in store.stop() }
        return (store, servers, defaults)
    }

    func testBothFeaturesAreOffAndStartNothing() async throws {
        let (store, servers, _) = make()
        XCTAssertFalse(store.recordsHistory)
        XCTAssertFalse(store.servesPhone)
        store.start(macID: UUID())
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(servers.all.isEmpty)
    }

    func testRecordingNeedsNoPhonePageAndEndsWithItsSwitch() async throws {
        let (store, servers, defaults) = make()
        let mac = UUID()
        store.start(macID: mac)
        store.recordsHistory = true
        try await waitUntil { store.isReady }
        XCTAssertTrue(defaults.bool(forKey: "crossbar.link.history"))
        let hello = try XCTUnwrap(servers.current?.sent.first)
        XCTAssertEqual(hello["phone"] as? Bool, false)
        XCTAssertEqual((hello["mac"] as? [String: String])?["id"], mac.uuidString.lowercased())
        XCTAssertEqual(store.historySince, Date(timeIntervalSince1970: 1_797_033_600))
        XCTAssertTrue(servers.tailscale.runs.isEmpty)

        store.recordsHistory = false
        try await waitUntil { servers.current?.hasEnded == true }
        XCTAssertNil(store.historySince)
        XCTAssertEqual(servers.all.count, 1)
    }

    func testThePhonePageStartsTheServerOverAndPublishesIt() async throws {
        let (store, servers, defaults) = make()
        store.start(macID: UUID())
        store.recordsHistory = true
        try await waitUntil { store.isReady }
        store.servesPhone = true
        try await waitUntil { store.address == .working(origin) }
        XCTAssertEqual(servers.all.count, 2)
        XCTAssertTrue(servers.all[0].hasEnded)
        XCTAssertEqual(servers.current?.last("publish")?["origin"] as? String, origin)
        XCTAssertEqual(defaults.integer(forKey: "crossbar.link.servePort"), 8_443)

        // The phone page records already, so the other switch starts nothing.
        store.recordsHistory = false
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(servers.all.count, 2)

        servers.tailscale.runs[0].end(1)
        try await waitUntil { servers.current?.last("publish")?["origin"] is NSNull }

        store.servesPhone = false
        try await waitUntil { servers.current?.hasEnded == true && servers.tailscale.runs.allSatisfy(\.hasEnded) }
        XCTAssertFalse(store.isReady)
    }

    func testAServerThatStartsOverIsToldTheAddressAgain() async throws {
        let (store, servers, _) = make()
        store.start(macID: UUID())
        store.servesPhone = true
        try await waitUntil { store.address == .working(origin) }
        servers.current?.end()
        try await waitUntil(timeout: .seconds(5)) { servers.all.count == 2 && servers.current?.last("publish")?["origin"] as? String == origin }
        XCTAssertTrue(servers.tailscale.runs[0].hasEnded, "the address must not lead to a port that is gone")
        XCTAssertEqual(servers.tailscale.runs.count, 2)
    }

    func testACodeLivesInTheStoreUntilItEnds() async throws {
        let (store, servers, _) = make()
        store.start(macID: UUID())
        store.servesPhone = true
        try await waitUntil { store.address == .working(origin) }
        store.isAddingPhone = true
        store.createCode(for: .phone(canChange: true))
        XCTAssertEqual(servers.current?.last("pair_start")?["can_change"] as? Bool, true)
        servers.current?.say(#"{"type":"pairing","code":"7K3M-Q9TD","can_change":true,"expires_at":1798341000}"#)
        try await waitUntil { store.code != nil }
        XCTAssertEqual(store.code, .init(code: "7K3M-Q9TD", guest: .phone(canChange: true), expiresAt: Date(timeIntervalSince1970: 1_798_341_000)))
        XCTAssertEqual(store.pairingLink, "\(origin)/#7K3M-Q9TD")

        servers.current?.say(#"{"type":"pairing","ended":"locked"}"#)
        try await waitUntil { store.ended == .locked }
        XCTAssertNil(store.code)
        XCTAssertTrue(store.isAddingPhone, "the user makes another one")
        servers.current?.say(#"{"type":"pairing","code":"AAAA-BBBB","can_change":true,"expires_at":1798341000}"#)
        servers.current?.say(#"{"type":"pairing","ended":"used"}"#)
        servers.current?.say(#"{"type":"devices","devices":[\#(iPhone)]}"#)
        try await waitUntil { store.devices.count == 1 }
        XCTAssertEqual(store.ended, .used)
        XCTAssertFalse(store.isAddingPhone)

        store.isAddingPhone = true
        XCTAssertNil(store.ended, "it says nothing about the next one")
        store.cancelCode()
        XCTAssertEqual(servers.current?.types.last, "pair_cancel")
        servers.current?.say(#"{"type":"pairing","ended":"cancelled"}"#)
        servers.current?.say(#"{"type":"devices","devices":[]}"#)
        try await waitUntil { store.devices.isEmpty }
        XCTAssertNil(store.ended)
    }

    func testPhonesAreChangedAndRemovedByTheServer() async throws {
        let (store, servers, _) = make()
        store.start(macID: UUID())
        store.recordsHistory = true
        try await waitUntil { store.isReady }
        servers.current?.say(#"{"type":"devices","devices":[\#(iPhone)]}"#)
        try await waitUntil { store.devices.count == 1 }
        store.setCanChange(true, store.devices[0])
        XCTAssertEqual(servers.current?.last("device_role")?["id"] as? String, "d1")
        XCTAssertFalse(store.devices[0].canChange, "it shows what the server has saved")
        store.remove(store.devices[0])
        XCTAssertEqual(servers.current?.last("device_remove")?["id"] as? String, "d1")
    }

    func testAStoreWithoutAServerOnlyRemembersTheSettings() {
        let defaults = isolatedDefaults()
        let store = LinkStore(defaults: defaults)
        store.start(macID: UUID())
        store.servesPhone = true
        store.createCode(for: .phone(canChange: true))
        XCTAssertFalse(store.isReady)
        XCTAssertTrue(LinkStore(defaults: defaults).servesPhone)
    }

    // MARK: Other Macs

    func testAMainMacServesWithoutThePhonePageAndMakesALink() async throws {
        let (store, servers, defaults) = make()
        store.start(macID: UUID())
        store.servesMacs = true
        try await waitUntil { store.address == .working(origin) }
        XCTAssertTrue(defaults.bool(forKey: "crossbar.link.macs"))
        XCTAssertEqual(servers.current?.sent.first?["phone"] as? Bool, false)
        XCTAssertEqual(servers.current?.sent.first?["macs"] as? Bool, true)
        store.createCode(for: .mac)
        XCTAssertEqual(servers.current?.last("pair_start")?["mac"] as? Bool, true)
        servers.current?.say(#"{"type":"pairing","code":"7K3M-Q9TD","can_change":false,"mac":true,"expires_at":1798341000}"#)
        try await waitUntil { store.code?.guest == .mac }
        XCTAssertEqual(store.pairingLink.flatMap { MainMacInvitation($0) }, MainMacInvitation(origin: origin, code: "7K3M-Q9TD"))
        servers.current?.say(#"{"type":"pairing","ended":"used"}"#)
        let mini = #"{"id":"d2","name":"Mac mini","can_change":false,"mac":"m2","created_at":1798340000,"last_seen_at":1798340400}"#
        servers.current?.say(#"{"type":"devices","devices":[\#(iPhone),\#(mini)]}"#)
        try await waitUntil { store.devices.count == 2 }
        XCTAssertEqual(store.endedGuest, .mac)
        XCTAssertEqual(store.phones.map(\.id), ["d1"])
        XCTAssertEqual(store.connectedMacs.map(\.id), ["d2"])
    }

    func testTheMainMacKeepsTheUsageOfTheOthersUntilTheyCannotConnect() async throws {
        let (store, servers, _) = make()
        var told = 0
        store.knownDidChange = { told += 1 }
        store.start(macID: UUID())
        store.servesMacs = true
        try await waitUntil { store.isReady }
        func say(_ day: Int, isAll: Bool, isLast: Bool) {
            servers.current?.say(
                #"{"type":"usage","revision":"s.\#(day)","is_all":\#(isAll),"is_last":\#(isLast),"days":[{"mac":"m2","day":\#(day),"parts":[[1,"codex","m","codex:a",1,7,0,0,0,0.5,1,7]]}]}"#)
        }
        say(1, isAll: true, isLast: false)
        say(2, isAll: false, isLast: true)
        try await waitUntil { told == 1 }
        XCTAssertEqual(store.known.usage.macs["m2"]?.keys.sorted(), [1, 2])
        servers.current?.end()
        try await waitUntil { !store.isReady }
        XCTAssertFalse(store.known.usage.macs.isEmpty, "it comes back in a moment")
        store.servesMacs = false
        XCTAssertTrue(store.known.usage.macs.isEmpty)
        XCTAssertEqual(told, 2)
    }

    func testAChangeOnAnotherMacIsFollowedToItsEnd() async throws {
        let servers = FakeServers(), defaults = isolatedDefaults()
        let store = servers.store(defaults, changeEnds: .milliseconds(400))
        addTeardownBlock { @MainActor in store.stop() }
        store.start(macID: UUID())
        store.servesMacs = true
        try await waitUntil { store.isReady }
        let account = AccountKey(rawValue: "codex:b"), seat = OtherMacSeat(mac: "m2", app: .codex)
        func say(_ change: String) {
            servers.current?.say(#"{"type":"macs","macs":[{"id":"m2","name":"Mac mini","online":true,"apps":[],"names":{}}],"changes":[\#(change)]}"#)
        }
        say("")
        try await waitUntil { store.otherMacs.map(\.name) == ["Mac mini"] }
        store.change(seat, to: account)
        let id = try XCTUnwrap(servers.current?.last("change")?["id"] as? String)
        XCTAssertEqual(servers.current?.last("change")?["account_id"] as? String, "codex:b")
        store.change(seat, to: account)
        XCTAssertEqual(servers.current?.types.filter { $0 == "change" }.count, 1, "one at a time")
        say(#"{"id":"\#(id)","state":"needs_confirmation","sessions":2,"title":"T","message":"M","confirm":"C"}"#)
        try await waitUntil { store.changesElsewhere[seat]?.question != nil }
        XCTAssertEqual(store.changesElsewhere[seat]?.question, .init(title: "T", message: "M", confirm: "C", sessions: 2))
        store.change(seat, to: account, confirmedSessions: 2)
        let second = try XCTUnwrap(servers.current?.last("change")?["id"] as? String)
        XCTAssertNotEqual(second, id)
        XCTAssertEqual(servers.current?.last("change")?["confirmed_sessions"] as? Int, 2)
        say(#"{"id":"\#(second)","state":"failed","message":"No."}"#)
        try await waitUntil { store.changesElsewhere[seat]?.failure == "No." }
        store.dismissChange(seat)
        XCTAssertNil(store.changesElsewhere[seat])

        store.change(seat, to: account)
        let third = try XCTUnwrap(servers.current?.last("change")?["id"] as? String)
        say(#"{"id":"\#(third)","state":"done"}"#)
        try await waitUntil { store.changesElsewhere.isEmpty }

        store.change(seat, to: account)
        try await waitUntil { store.changesElsewhere[seat]?.failure != nil }
        XCTAssertEqual(store.changesElsewhere[seat]?.progress.state, .unknown, "nobody said anything")
    }

    func testFailedSaveLeavesTheNewConnection() async {
        let defaults = isolatedDefaults(), main = FakeMainMac()
        let storage = MainMacStorage(
            defaults: defaults, load: { _ in nil }, save: { _, _ in throw CocoaError(.fileWriteUnknown) }, delete: { _ in })
        let store = FakeServers().store(defaults, storage: storage, transport: main)
        defer { store.stop() }
        store.start(macID: UUID())
        store.typedLink = "\(origin)/#7K3M-Q9TD"
        await store.connect()
        XCTAssertEqual(store.connectFailure, "CrossBar couldn't save the connection in the Keychain.")
        XCTAssertNil(storage.saved)
        XCTAssertEqual(main.requests, ["POST /api/v1/mac/pair", "DELETE /api/v1/mac"])
    }

    func testALinkConnectsThisMacUntilItDisconnects() async throws {
        let servers = FakeServers(), defaults = isolatedDefaults(), main = FakeMainMac(), storage = MainMacStorage.memory(defaults)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LinkStoreTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = OtherMacsFile(url: folder.appendingPathComponent("usage.json")), mini = "5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10"
        let store = servers.store(defaults, storage: storage, otherMacsFile: file, transport: main)
        addTeardownBlock { @MainActor in store.stop() }
        store.start(macID: UUID())
        store.servesMacs = true
        store.isEnteringLink = true
        store.typedLink = "https://example.com/page#x"
        await store.connect()
        XCTAssertEqual(store.connectFailure?.hasPrefix("This isn't a link"), true)
        XCTAssertTrue(main.requests.isEmpty)
        store.typedLink = "\(origin)/#wrong"
        await store.connect()
        XCTAssertEqual(store.connectFailure, "That code isn't right. Check it on your Mac.")
        XCTAssertNil(store.mainMacName)
        store.typedLink = " \(origin)/#7K3M-Q9TD\n"
        await store.connect()
        XCTAssertNil(store.connectFailure)
        XCTAssertFalse(store.isEnteringLink)
        XCTAssertFalse(store.servesMacs, "only one Mac is the main one")
        XCTAssertEqual(store.mainMacName, "Mac mini")
        try await waitUntil { store.mainMacStatus == .connected }
        XCTAssertEqual(store.otherMacs.map(\.isOnline), [true])
        try await waitUntil { store.known.usage.macs[mini]?[20_814]?.count == 1 }
        XCTAssertFalse(String(describing: defaults.dictionaryRepresentation()).contains(FakeMainMac.token))

        // The next launch knows it.
        store.stop()
        file.finish()
        let mode = try FileManager.default.attributesOfItem(atPath: file.url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertNil(file.read(main: "another"))
        let next = servers.store(defaults, storage: storage, otherMacsFile: file, transport: main)
        addTeardownBlock { @MainActor in next.stop() }
        next.start(macID: UUID())
        XCTAssertEqual(next.mainMacName, "Mac mini")
        XCTAssertEqual(next.known, store.known, "before anyone answered")
        XCTAssertEqual(next.macNames, [mini: "Mac mini"])
        try await waitUntil { next.mainMacStatus == .connected }
        main.set { $0.isReachable = false }
        try await waitUntil(timeout: .seconds(5)) { next.mainMacStatus == .unreachable }
        XCTAssertEqual(next.otherMacs.map(\.isOnline), [false])
        XCTAssertNotNil(next.otherMacs.first?.lastSeenAt)

        main.set { $0.isReachable = true }
        next.disconnect()
        XCTAssertNil(next.mainMacName)
        XCTAssertTrue(next.known.usage.macs.isEmpty)
        file.finish()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.url.path))
        XCTAssertTrue(next.otherMacs.isEmpty)
        XCTAssertNil(storage.saved)
        try await waitUntil { main.requests.contains { $0.hasPrefix("DELETE") } }
    }

    // MARK: Names and the hub

    func testANameIsKeptAndTheOneThatWasChosenLastCounts() async throws {
        let (store, servers, defaults) = make()
        store.start(macID: UUID())
        let computer = store.ownName
        store.rename(nil, to: "  ")
        XCTAssertEqual(store.ownName, computer)
        store.rename(nil, to: " Desk ")
        XCTAssertEqual(store.ownName, "Desk")
        store.servesMacs = true
        try await waitUntil { servers.current?.last("rename") != nil }
        XCTAssertEqual((servers.current?.sent.first?["mac"] as? [String: Any])?["name"] as? String, "Desk")
        let at = try XCTUnwrap(store.chosenName?.namedAt)
        servers.current?.say(#"{"type":"renamed","name":"Old","named_at":\#(at - 1)}"#)
        servers.current?.say(#"{"type":"renamed","name":"New","named_at":\#(at + 1)}"#)
        try await waitUntil { store.ownName == "New" }
        XCTAssertEqual(servers.store(defaults).ownName, "New")
    }

    func testAddingIsGivenUpWithoutATrace() async throws {
        let (store, servers, _) = make()
        store.start(macID: UUID())
        store.addMac()
        try await waitUntil { servers.current?.last("pair_start") != nil }
        store.cancelAddingMac()
        XCTAssertFalse(store.servesMacs)
        store.addMac()
        try await waitUntil { servers.all.count == 2 && servers.current?.last("pair_start") != nil }
        servers.current?.say(#"{"type":"pairing","code":"7K3M-Q9TD","can_change":false,"mac":true,"expires_at":4000000000}"#)
        try await waitUntil { store.macInvitation != nil }
        servers.current?.say(#"{"type":"pairing","ended":"expired"}"#)
        try await waitUntil { !store.servesMacs && !store.isAddingMac }
        XCTAssertEqual(store.ended, .expired)
    }

    func testAHubWithoutMacsEndsWhenCrossBarIsOpenedAgain() async throws {
        let (store, servers, defaults) = make()
        store.start(macID: UUID())
        store.servesMacs = true
        try await waitUntil { store.isReady }
        servers.current?.say(#"{"type":"devices","devices":[]}"#)
        servers.current?.say(#"{"type":"macs","macs":[{"id":"m2","name":"Mac mini","online":true,"apps":[],"names":{}}],"changes":[]}"#)
        try await waitUntil { !store.otherMacs.isEmpty }
        XCTAssertTrue(store.servesMacs, "a Mac that was removed still has to learn it")
        store.stop()
        let next = servers.store(defaults)
        addTeardownBlock { @MainActor in next.stop() }
        next.start(macID: UUID())
        try await waitUntil { !next.servesMacs }
    }
}
