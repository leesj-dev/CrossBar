import AppKit
import CrossBarLink
import CrossBarSeats
import Foundation
import Observation

/// The limit history and the phone page as Settings shows them. It starts and stops the server that does both and
/// keeps the page's address up. Made without a server it only remembers the settings, so no test starts a process.
@MainActor
@Observable
final class LinkStore {
    nonisolated static let historyKey = "crossbar.link.history"
    nonisolated static let phoneKey = "crossbar.link.phone"
    nonisolated static let portKey = "crossbar.link.servePort"

    /// A code that a phone can be connected with now.
    struct PairingCode: Equatable {
        let code: String
        let canChange: Bool
        let expiresAt: Date
    }

    var recordsHistory: Bool {
        didSet {
            guard recordsHistory != oldValue else { return }
            defaults.set(recordsHistory, forKey: Self.historyKey)
            // The phone page records already.
            if !servesPhone { apply() }
        }
    }

    var servesPhone: Bool {
        didSet {
            guard servesPhone != oldValue else { return }
            defaults.set(servesPhone, forKey: Self.phoneKey)
            isAddingPhone = false
            apply()
        }
    }

    private(set) var problem: LinkServer.Problem?
    private(set) var historySince: Date?
    private(set) var devices: [LinkDevice] = []
    private(set) var address = PhoneAddress.connecting
    /// Kept here rather than in the view, because the panel closes while the user types it on the phone.
    private(set) var code: PairingCode?
    /// Why there is no code any more, until the user has seen it.
    private(set) var ended: LinkPairing.End?
    /// Whether Settings shows what Add Phone opens.
    var isAddingPhone = false {
        didSet { if isAddingPhone, !oldValue { ended = nil } }
    }

    @ObservationIgnored let dataFolder: URL?
    /// Where the Tailscale app is, for the button that opens it.
    @ObservationIgnored let tailscaleApp: () -> URL?
    /// Called when the server is ready for everything it has to know.
    @ObservationIgnored var onReady: () -> Void = {}
    @ObservationIgnored var onRequest: (LinkRequest) -> Void = { _ in }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let server: LinkServer?
    @ObservationIgnored private let publisher: PhonePublisher?
    @ObservationIgnored private var macID: UUID?
    @ObservationIgnored private var publishedPort: Int?
    @ObservationIgnored private var publishedOrigin: String?
    @ObservationIgnored private var wakes: Task<Void, Never>?

    init(
        defaults: UserDefaults, server: LinkServer? = nil, publisher: PhonePublisher? = nil, dataFolder: URL? = nil,
        tailscaleApp: @escaping () -> URL? = { nil }
    ) {
        self.defaults = defaults
        self.server = server
        self.publisher = publisher
        self.dataFolder = dataFolder
        self.tailscaleApp = tailscaleApp
        recordsHistory = defaults.bool(forKey: Self.historyKey)
        servesPhone = defaults.bool(forKey: Self.phoneKey)
        server?.didChange = { [weak self] in self?.serverChanged() }
        server?.onEvent = { [weak self] in self?.receive($0) }
        publisher?.didChange = { [weak self] in self?.addressChanged() }
        publisher?.savedPort = { defaults.object(forKey: Self.portKey) as? Int }
        publisher?.savePort = { defaults.set($0, forKey: Self.portKey) }
    }

    /// The store of this Mac's real server and Tailscale. Only the app makes one, once it holds the single-instance
    /// lock.
    static func live(defaults: UserDefaults = .standard) -> LinkStore {
        let program = ServerProgram.live()
        let apps: @Sendable () -> [URL] = {
            Tailscale.bundleIdentifiers.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
        }
        return LinkStore(
            defaults: defaults,
            server: LinkServer(program: program) { AppLog.notice(.link, $0) },
            publisher: PhonePublisher(tailscale: .live(apps: apps)) { AppLog.notice(.link, $0) },
            dataFolder: program.dataFolder, tailscaleApp: { apps().first })
    }

    // MARK: Running

    var isReady: Bool { server?.ready != nil }

    func start(macID: UUID) {
        guard self.macID == nil else { return }
        self.macID = macID
        apply()
        guard publisher != nil else { return }
        wakes = Task { [weak self] in
            for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification).map({ _ in }) {
                self?.lookAgain()
            }
        }
    }

    /// For quitting: the server and Tailscale's command end with their pipes, and nothing waits for them.
    func stop() {
        wakes?.cancel()
        publisher?.closeNow()
        server?.closeNow()
    }

    private func apply() {
        guard let macID else { return }
        guard servesPhone || recordsHistory else {
            server?.stop()
            (devices, historySince) = ([], nil)
            return
        }
        server?.run(LinkHello(appVersion: AppInfo.version, macID: macID, macName: MacName.current, phone: servesPhone))
    }

    /// Try Now: starts the server without waiting for its next turn.
    func tryServerNow() { apply() }

    func send(_ message: LinkMessage) { server?.send(message) }

    private func serverChanged() {
        problem = server?.problem
        guard let ready = server?.ready else {
            code = nil
            publishedPort = nil
            publisher?.stop()
            return
        }
        historySince = ready.historySince.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        guard ready.port != publishedPort else { return }
        publishedPort = ready.port
        // A new server knows no address yet.
        publishedOrigin = nil
        if let port = ready.port { publisher?.publish(port: port) }
    }

    func receive(_ event: LinkEvent) {
        switch event {
        case .ready:
            onReady()
        case .devices(let devices):
            self.devices = devices
        case .pairing(.code(let text, let canChange, let expiresAt)):
            ended = nil
            code = PairingCode(code: text, canChange: canChange, expiresAt: Date(timeIntervalSince1970: TimeInterval(expiresAt)))
        case .pairing(.ended(let end)):
            code = nil
            ended = end == .cancelled ? nil : end
            if end == .used { isAddingPhone = false }
        case .request(let request):
            onRequest(request)
        }
    }

    // MARK: Address

    private func addressChanged() {
        guard let publisher else { return }
        address = publisher.address
        var origin: String?
        if case .working(let url) = address { origin = url }
        guard origin != publishedOrigin else { return }
        publishedOrigin = origin
        send(.publish(origin: origin))
    }

    /// Something about Tailscale may have changed.
    func lookAgain() { publisher?.look() }
    func tryAddressAgain() { publisher?.tryAgain() }
    func useAnotherAddress() { publisher?.useAnotherPort() }

    // MARK: Phones

    func createCode(canChange: Bool) { send(.pairStart(canChange: canChange)) }

    func cancelCode() {
        isAddingPhone = false
        send(.pairCancel)
    }

    /// The user has read how the last code ended.
    func dismissEnded() { ended = nil }

    func setCanChange(_ canChange: Bool, _ device: LinkDevice) { send(.deviceRole(id: device.id, canChange: canChange)) }

    func remove(_ device: LinkDevice) { send(.deviceRemove(id: device.id)) }

    /// What the QR code holds. The page takes the code from the part after `#`, which never reaches a server.
    var pairingLink: String? {
        guard case .working(let origin) = address, let code else { return nil }
        return "\(origin)/#\(code.code)"
    }
}
