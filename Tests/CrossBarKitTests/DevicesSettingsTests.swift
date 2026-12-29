import AppKit
import CoreImage
import CrossBarServer
import SwiftUI
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit
@testable import CrossBarLink

@MainActor
final class DevicesSettingsTests: QuietWindowTestCase {
    private var opened: [URL] = []

    private struct Tab {
        let link: LinkStore
        let servers: FakeServers
        let host: NSView
    }

    private func make(
        tailscale: String = FakeTailscale.running, app: URL? = nil, conceals: Bool = false, main: FakeMainMac? = nil,
        tab: SettingsTab = .devices
    ) -> Tab {
        readsAccessibility()
        opened = []
        let servers = FakeServers()
        servers.tailscale.set(status: tailscale)
        let defaults = isolatedDefaults()
        let link = servers.store(defaults, tailscaleApp: app, transport: main)
        let container = AppContainer.forTesting(
            accounts: AccountStore.forTesting(defaults: defaults), defaults: defaults, link: link)
        container.popover.screen = .settings
        container.popover.settingsTab = tab
        let settings = SettingsScreen(openURL: { [weak self] in self?.opened.append($0) })
            .defaultAppStorage(defaults)
            .environment(\.concealsAccountNames, conceals)
            .environment(container)
            .environment(container.layout)
            .environment(container.popover)
            .environment(container.limitsStore)
        let (_, host) = show(settings, size: CGSize(width: PanelMetrics.width, height: 900))
        addTeardownBlock { @MainActor in link.stop() }
        link.start(macID: UUID())
        return Tab(link: link, servers: servers, host: host)
    }

    private func waitFor(_ text: String, in tab: Tab, line: UInt = #line) async throws {
        try await waitUntil({ self.accessibleTexts(in: tab.host).contains(text) }, line: line)
    }

    private func press(_ label: String, in tab: Tab, line: UInt = #line) throws {
        pressAccessibly(try XCTUnwrap(accessibleButton(label, in: tab.host), label, line: line))
    }

    func testWhatIsInTheWayOfThePageAndWhatHelps() async throws {
        func status(_ state: String) -> String { FakeTailscale.running.replacingOccurrences(of: "Running", with: state) }
        let app = URL(fileURLWithPath: "/fake/Tailscale.app")
        for (text, message, button, url) in [
            ("{}", "Tailscale is off. Turn it on to use the web dashboard.", "Open Tailscale", app),
            (status("NeedsLogin"), "Sign in to Tailscale to use the web dashboard.", "Open Tailscale", app),
            (status("NeedsMachineAuth"), "This Mac is waiting for approval in Tailscale.", nil, nil),
            (#"{"BackendState":"Running"}"#, "Turn on MagicDNS and HTTPS Certificates in Tailscale.", "Open Tailscale Settings…",
             URL(string: "https://login.tailscale.com/admin/dns")!)
        ] as [(String, String, String?, URL?)] {
            let tab = make(tailscale: text, app: app)
            tab.link.servesPhone = true
            try await waitFor(message, in: tab)
            if let button { try press(button, in: tab) }
            XCTAssertEqual(opened, [url].compactMap { $0 })
            XCTAssertNil(accessibleButton("Add Device…", in: tab.host))
        }
        let noApp = make(tailscale: "{}")
        noApp.link.servesPhone = true
        try await waitFor("Tailscale is off. Turn it on to use the web dashboard.", in: noApp)
        XCTAssertNil(accessibleButton("Open Tailscale", in: noApp.host))
    }

    func testAddingAPhone() async throws {
        let tab = make()
        tab.link.servesPhone = true
        try await waitFor("https://test-mac.example.ts.net:8443", in: tab)
        try press("Add Device…", in: tab)
        try await waitFor("Can change accounts", in: tab)
        try press("Create Code", in: tab)
        try await waitUntil { tab.servers.current?.last("pair_start")?["can_change"] as? Bool == false }

        tab.servers.current?.say(#"{"type":"pairing","code":"7K3M-Q9TD","can_change":false,"expires_at":4000000000}"#)
        try await waitFor("7K3M-Q9TD", in: tab)
        XCTAssertTrue(accessibleTexts(in: tab.host).contains("QR Code"))
        tab.servers.current?.say(#"{"type":"pairing","ended":"used"}"#)
        tab.servers.current?.say(#"{"type":"devices","devices":[{"id":"a","name":"iPhone","can_change":false,"created_at":2,"last_seen_at":2},{"id":"b","name":"iPad","can_change":false,"created_at":1,"last_seen_at":1}]}"#)
        try await waitFor("iPhone connected.", in: tab)
        XCTAssertFalse(accessibleTexts(in: tab.host).contains("7K3M-Q9TD"))
        XCTAssertNotNil(accessibleButton("Add Device…", in: tab.host))
    }

    func testTheDevicesShowOnlyWhileTheDashboardIsOn() async throws {
        let tab = make()
        tab.link.servesPhone = true
        tab.link.recordsHistory = true
        try await waitFor("https://test-mac.example.ts.net:8443", in: tab)
        let devices = #"{"type":"devices","devices":[{"id":"a","name":"iPhone","can_change":false,"created_at":2,"last_seen_at":2}]}"#
        tab.servers.current?.say(devices)
        try await waitFor("iPhone", in: tab)
        tab.link.servesPhone = false
        // The server starts over without the page, and still knows them.
        try await waitUntil { tab.servers.current?.last("hello")?["phone"] as? Bool == false && tab.link.phones.isEmpty }
        tab.servers.current?.say(devices)
        try await waitUntil { !tab.link.phones.isEmpty }
        try await waitUntil { !self.accessibleTexts(in: tab.host).contains("iPhone") }
        XCTAssertNil(accessibleButton("Add Device…", in: tab.host))
    }

    func testTheHistoryIsOnAndLockedWhileTheDashboardUsesIt() async throws {
        let tab = make(tab: .advanced)
        func history() -> NSObject? {
            accessibleNodes(in: tab.host).first {
                $0.value(forKey: "accessibilityRole") as? String == "AXCheckBox" && accessibleTexts(in: $0).contains("Record Limit History")
            }
        }
        func isOn() -> Bool? { (history()?.value(forKey: "accessibilityValue") as? NSNumber)?.boolValue }
        func isEnabled() -> Bool? { history()?.value(forKey: "isAccessibilityEnabled") as? Bool }
        try await waitUntil { isOn() == false && isEnabled() == true }
        tab.link.servesPhone = true
        try await waitUntil { isOn() == true && isEnabled() == false }
        XCTAssertFalse(tab.link.recordsHistory, "the user's own choice stays")
    }

    func testAddingAMac() async throws {
        let tab = make()
        try await waitFor("This Mac", in: tab)
        try press("Add Mac…", in: tab)
        try await waitUntil { tab.servers.current?.last("pair_start")?["mac"] as? Bool == true }
        XCTAssertTrue(tab.link.servesMacs, "the first Mac that adds another one is the hub")
        XCTAssertNotNil(accessibleButton("Connect", in: tab.host))

        tab.servers.current?.say(#"{"type":"pairing","code":"7K3M-Q9TD","can_change":false,"mac":true,"expires_at":4000000000}"#)
        try await waitFor("https://test-mac.example.ts.net:8443/#7K3M-Q9TD", in: tab)
        tab.servers.current?.say(#"{"type":"pairing","ended":"used"}"#)
        tab.servers.current?.say(#"{"type":"devices","devices":[{"id":"a","name":"MacBook Pro","can_change":false,"mac":"m2","created_at":2,"last_seen_at":2}]}"#)
        try await waitFor("This Mac · Hub", in: tab)
        try await waitFor("MacBook Pro connected.", in: tab)
        XCTAssertFalse(accessibleTexts(in: tab.host).contains { $0.contains("7K3M") })
        try press("Add Mac…", in: tab)
        try await waitUntil { self.accessibleButton("Cancel", in: tab.host) != nil }
        XCTAssertNil(accessibleButton("Connect", in: tab.host), "a hub connects to no other")
        try press("Cancel", in: tab)
        XCTAssertTrue(tab.link.servesMacs)
    }

    func testConnectingToTheHub() async throws {
        let main = FakeMainMac()
        let tab = make(main: main)
        try await waitFor("This Mac", in: tab)
        try press("Add Mac…", in: tab)
        tab.link.typedLink = "https://mac-mini.example.ts.net:8443"
        try await waitUntil { self.accessibleButton("Connect", in: tab.host)?.value(forKey: "isAccessibilityEnabled") as? Bool == true }
        try press("Connect", in: tab)
        try await waitFor("This isn't a link from CrossBar. On the other Mac, go to Settings > Devices and click Add Mac.", in: tab)

        tab.link.typedLink = "https://mac-mini.example.ts.net:8443/#7K3M-Q9TD"
        try press("Connect", in: tab)
        try await waitFor("Hub · Connected", in: tab)
        XCTAssertFalse(tab.link.servesMacs)
        // The hub makes the link.
        try press("Add Mac…", in: tab)
        try await waitFor("https://mac-mini.example.ts.net:8443/#AAAA-BBBB", in: tab)
        try press("Cancel", in: tab)
        try await waitUntil { main.requests.contains("DELETE /api/v1/mac/invite") }
        main.set { $0.isReachable = false }
        try await waitFor("Can't reach Mac mini. Make sure CrossBar is open on it and both Macs use Tailscale.", in: tab)
    }

    func testWhatIsWrittenUnderAMac() {
        let now = Date(timeIntervalSince1970: 1_798_340_400)
        func status(_ isOwn: Bool, _ isHub: Bool, online: Bool = true, seen: Int? = nil, hub: MainMacLink.Status? = nil) -> String {
            MyMacsSettings.status(
                .init(id: "m", name: "Mac", isOwn: isOwn, isHub: isHub, isOnline: online, lastSeenAt: seen), hub: hub, now: now)
        }
        XCTAssertEqual(status(true, false), "This Mac")
        XCTAssertEqual(status(true, true), "This Mac · Hub")
        XCTAssertEqual(status(false, true, hub: .connected), "Hub · Connected")
        XCTAssertEqual(status(false, true, online: false, hub: .connecting), "Hub · Connecting…")
        XCTAssertEqual(status(false, false, online: false, seen: 1_798_340_100), "Last seen 5 minutes ago")
        XCTAssertEqual(status(false, false, online: false), "Not connected")
    }

    func testPrivacyModeHidesTheCodeAndTheAddress() async throws {
        let tab = make(conceals: true)
        tab.link.servesPhone = true
        try await waitUntil { if case .working = tab.link.address { true } else { false } }
        tab.servers.current?.say(#"{"type":"pairing","code":"7K3M-Q9TD","can_change":false,"expires_at":4000000000}"#)
        try await waitUntil { self.accessibleTexts(in: tab.host).filter { $0 == "Hidden by Privacy Mode" }.count >= 2 }
        let texts = accessibleTexts(in: tab.host)
        XCTAssertFalse(texts.contains { $0.contains("7K3M") || $0.contains("ts.net") || $0 == "QR Code" }, "\(texts)")
    }

    func testWhyTheServerDoesNotRunShowsUnderTheSwitchThatIsOn() async throws {
        let cases: [(ServerFailure, String)] = [
            (.newerDatabase, "This history was saved by a newer version of CrossBar. Update CrossBar to use it."),
            (.unreadableData("broken"), "CrossBar can't read its limit history."),
            (.missingPage, "CrossBar's history service is damaged. Install CrossBar again.")
        ]
        for (failure, text) in cases {
            for phone in [false, true] {
                let tab = make(tab: phone ? .devices : .advanced)
                tab.servers.fail(failure)
                if phone { tab.link.servesPhone = true } else { tab.link.recordsHistory = true }
                try await waitFor(text, in: tab)
                XCTAssertEqual(
                    accessibleNodes(in: tab.host).filter {
                        $0.value(forKey: "accessibilityRole") as? String == "AXStaticText" && accessibleTexts(in: $0).contains(text)
                    }.count,
                    1, "it shows once")
            }
        }
    }

    func testSentencesWithTimes() {
        let now = Date(timeIntervalSince1970: 1_798_340_400)
        func used(_ seconds: Int) -> String {
            DevicesSettings.lastUsed(
                LinkDevice(id: "a", name: "iPhone", canChange: false, createdAt: 0, lastSeenAt: 1_798_340_400 - seconds), now: now)
        }
        XCTAssertEqual(used(20), "Last used just now")
        XCTAssertEqual(used(300), "Last used 5 minutes ago")
        XCTAssertEqual(used(3 * 86_400), "Last used 3 days ago")
        XCTAssertEqual(PairingCodeView.remaining(until: now.addingTimeInterval(581), now: now), "Expires in 9:41")
        XCTAssertEqual(PairingCodeView.remaining(until: now, now: now.addingTimeInterval(3)), "Expires in 0:00")
    }

    func testTheQRCodeHoldsTheLink() throws {
        let link = "https://test-mac.example.ts.net:8443/#7K3M-Q9TD"
        let image = CIImage(cgImage: try XCTUnwrap(QRCode.image(link)))
        let padded = image.composited(over: CIImage(color: .white).cropped(to: image.extent.insetBy(dx: -60, dy: -60)))
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        let found = detector?.features(in: padded).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        XCTAssertEqual(found, [link])
    }
}
