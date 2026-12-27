import CrossBarSeats
import XCTest
@testable import CrossBarKit
@testable import CrossBarLink

@MainActor
final class LinkStoreTests: XCTestCase {
    private let origin = "https://test-mac.example.ts.net:8444"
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
        XCTAssertEqual(defaults.integer(forKey: "crossbar.link.servePort"), 8_444)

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
        servers.current?.end(1)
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
        store.createCode(canChange: true)
        XCTAssertEqual(servers.current?.last("pair_start")?["can_change"] as? Bool, true)
        servers.current?.say(#"{"type":"pairing","code":"7K3M-Q9TD","can_change":true,"expires_at":1798341000}"#)
        try await waitUntil { store.code != nil }
        XCTAssertEqual(store.code, .init(code: "7K3M-Q9TD", canChange: true, expiresAt: Date(timeIntervalSince1970: 1_798_341_000)))
        XCTAssertEqual(store.pairingLink, "\(origin)/#7K3M-Q9TD")

        servers.current?.say(#"{"type":"pairing","ended":"locked"}"#)
        try await waitUntil { store.ended == .locked }
        XCTAssertNil(store.code)
        XCTAssertTrue(store.isAddingPhone, "the user makes another one")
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
        store.createCode(canChange: true)
        XCTAssertFalse(store.isReady)
        XCTAssertTrue(LinkStore(defaults: defaults).servesPhone)
    }
}
