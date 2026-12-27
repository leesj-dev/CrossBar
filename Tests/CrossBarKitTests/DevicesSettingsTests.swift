import AppKit
import CoreImage
import SwiftUI
import XCTest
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

    private func make(tailscale: String = FakeTailscale.running, app: URL? = nil, conceals: Bool = false, main: FakeMainMac? = nil) -> Tab {
        readsAccessibility()
        opened = []
        let servers = FakeServers()
        servers.tailscale.set(status: tailscale)
        let defaults = isolatedDefaults()
        let link = servers.store(defaults, tailscaleApp: app, transport: main)
        let container = AppContainer.forTesting(
            accounts: AccountStore(defaults: defaults, vault: InMemoryCredentialVault()), defaults: defaults, link: link)
        container.popover.screen = .settings
        container.popover.settingsTab = .devices
        let settings = SettingsScreen(openURL: { [weak self] in self?.opened.append($0) })
            .defaultAppStorage(defaults)
            .environment(\.concealsAccountNames, conceals)
            .environment(container)
            .environment(container.layout)
            .environment(container.popover)
            .environment(container.dataStore)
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
            ("{}", "Tailscale is off. Turn it on to use the phone page.", "Open Tailscale", app),
            (status("NeedsLogin"), "Sign in to Tailscale to use the phone page.", "Open Tailscale", app),
            (status("NeedsMachineAuth"), "This Mac is waiting for approval in Tailscale.", nil, nil),
            (#"{"BackendState":"Running"}"#, "Turn on MagicDNS and HTTPS Certificates in Tailscale.", "Open Tailscale Settings…",
             URL(string: "https://login.tailscale.com/admin/dns")!)
        ] as [(String, String, String?, URL?)] {
            let tab = make(tailscale: text, app: app)
            tab.link.servesPhone = true
            try await waitFor(message, in: tab)
            if let button { try press(button, in: tab) }
            XCTAssertEqual(opened, [url].compactMap { $0 })
            XCTAssertNil(accessibleButton("Add Phone…", in: tab.host))
        }
        let noApp = make(tailscale: "{}")
        noApp.link.servesPhone = true
        try await waitFor("Tailscale is off. Turn it on to use the phone page.", in: noApp)
        XCTAssertNil(accessibleButton("Open Tailscale", in: noApp.host))
    }

    func testAddingAPhone() async throws {
        let tab = make()
        tab.link.servesPhone = true
        try await waitFor("https://test-mac.example.ts.net:8443", in: tab)
        try press("Add Phone…", in: tab)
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
        XCTAssertNotNil(accessibleButton("Add Phone…", in: tab.host))
    }

    func testAddingAMac() async throws {
        let tab = make()
        tab.link.servesMacs = true
        try await waitUntil { self.accessibleButton("Add Mac…", in: tab.host) != nil }
        XCTAssertNil(accessibleButton("Connect to Another Mac…", in: tab.host), "a main Mac connects to no other")
        try press("Add Mac…", in: tab)
        try await waitUntil { tab.servers.current?.last("pair_start")?["mac"] as? Bool == true }

        tab.servers.current?.say(#"{"type":"pairing","code":"7K3M-Q9TD","can_change":false,"mac":true,"expires_at":4000000000}"#)
        try await waitFor("https://test-mac.example.ts.net:8443/#7K3M-Q9TD", in: tab)
        tab.servers.current?.say(#"{"type":"pairing","ended":"used"}"#)
        tab.servers.current?.say(#"{"type":"devices","devices":[{"id":"a","name":"MacBook Pro","can_change":false,"mac":"m2","created_at":2,"last_seen_at":2}]}"#)
        try await waitUntil { self.accessibleButton("Remove MacBook Pro", in: tab.host) != nil }
        XCTAssertFalse(accessibleTexts(in: tab.host).contains { $0.contains("7K3M") })
    }

    func testConnectingToTheMainMac() async throws {
        let main = FakeMainMac()
        let tab = make(main: main)
        try await waitUntil { self.accessibleButton("Connect to Another Mac…", in: tab.host) != nil }
        try press("Connect to Another Mac…", in: tab)
        tab.link.typedLink = "https://mac-mini.example.ts.net:8443"
        try await waitUntil { self.accessibleButton("Connect", in: tab.host)?.value(forKey: "isAccessibilityEnabled") as? Bool == true }
        try press("Connect", in: tab)
        try await waitFor("This isn't a link from CrossBar. On the other Mac, go to Settings > Devices and click Add Mac.", in: tab)

        tab.link.typedLink = "https://mac-mini.example.ts.net:8443/#7K3M-Q9TD"
        try press("Connect", in: tab)
        try await waitFor("Connected to Mac mini", in: tab)
        XCTAssertNotNil(accessibleButton("Disconnect…", in: tab.host))
        main.set { $0.isReachable = false }
        try await waitFor("Can't reach Mac mini. Make sure CrossBar is open on it and both Macs use Tailscale.", in: tab)
        try await waitFor("Not connected to Mac mini", in: tab)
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
        for (status, text) in [
            (10, "This history was saved by a newer version of CrossBar. Update CrossBar to use it."),
            (11, "CrossBar can't read its limit history."),
            (13, "CrossBar's history service is damaged. Install CrossBar again.")
        ] {
            for phone in [false, true] {
                let tab = make()
                if phone { tab.link.servesPhone = true } else { tab.link.recordsHistory = true }
                try await waitUntil { tab.link.isReady }
                tab.servers.current?.end(Int32(status))
                try await waitFor(text, in: tab)
                XCTAssertEqual(
                    accessibleNodes(in: tab.host).filter { $0.value(forKey: "accessibilityRole") as? String == "AXStaticText" && accessibleTexts(in: $0).contains(text) }.count,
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
        XCTAssertEqual(DevicesSettings.recording(since: nil), "Recorded while CrossBar is open.")
        XCTAssertTrue(DevicesSettings.recording(since: now).hasPrefix("Recorded while CrossBar is open. Recording since "))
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
