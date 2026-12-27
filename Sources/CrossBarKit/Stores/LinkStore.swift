import AppKit
import CrossBarLink
import CrossBarSeats
import Foundation
import Observation

/// The limit history, the phone page and the other Macs. It starts and stops the server and keeps its address up, or
/// connects to the main Mac, whose server knows the other Macs. Made without a server it only remembers the
/// settings, so no test starts a process.
@MainActor
@Observable
final class LinkStore {
    nonisolated static let historyKey = "crossbar.link.history"
    nonisolated static let phoneKey = "crossbar.link.phone"
    nonisolated static let macsKey = "crossbar.link.macs"
    nonisolated static let portKey = "crossbar.link.servePort"

    /// A code that a phone or a Mac can be connected with now.
    struct PairingCode: Equatable {
        let code: String
        let guest: LinkGuest
        let expiresAt: Date
    }

    var recordsHistory: Bool {
        didSet {
            guard recordsHistory != oldValue else { return }
            defaults.set(recordsHistory, forKey: Self.historyKey)
            // A server that others use records already.
            if !isServing { apply() }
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

    /// Makes this Mac the main Mac.
    var servesMacs: Bool {
        didSet {
            guard servesMacs != oldValue else { return }
            defaults.set(servesMacs, forKey: Self.macsKey)
            cancelCode(for: .mac)
            apply()
        }
    }

    /// Whether phones or other Macs can connect to this one.
    var isServing: Bool { servesPhone || servesMacs }

    private(set) var problem: LinkServer.Problem?
    private(set) var historySince: Date?
    private(set) var devices: [LinkDevice] = []
    private(set) var address = PhoneAddress.connecting
    /// Kept here rather than in the view, because the panel closes while the user types it on the phone.
    private(set) var code: PairingCode?
    /// Why there is no code any more, until the user has seen it.
    private(set) var ended: LinkPairing.End?
    private(set) var endedGuest: LinkGuest?
    /// Whether Settings shows what Add Phone opens.
    var isAddingPhone = false {
        didSet { if isAddingPhone, !oldValue { ended = nil } }
    }

    /// The Macs beside this one, as they last reported.
    private(set) var otherMacs: [LinkMac] = []
    private(set) var changesElsewhere: [OtherMacSeat: OtherMacChange] = [:]
    /// What the other Macs used, and what they are called.
    @ObservationIgnored private(set) var usageElsewhere = OtherMacsUsage()
    @ObservationIgnored private(set) var macNames: [String: String] = [:]
    /// The Mac this one is connected to.
    private(set) var mainMacName: String?
    private(set) var mainMacStatus: MainMacLink.Status?
    private(set) var isConnecting = false
    /// Why the last link didn't connect this Mac.
    private(set) var connectFailure: String?
    /// Whether Settings shows the field for the link, and what is in it. The panel closes while the user copies it.
    var isEnteringLink = false {
        didSet { if !isEnteringLink { (typedLink, connectFailure) = ("", nil) } }
    }
    var typedLink = ""

    @ObservationIgnored let dataFolder: URL?
    /// Where the Tailscale app is, for the button that opens it.
    @ObservationIgnored let tailscaleApp: () -> URL?
    /// Called when the server is ready for everything it has to know.
    @ObservationIgnored var onReady: () -> Void = {}
    /// Called when `usageElsewhere` or `macNames` changed.
    @ObservationIgnored var usageDidChange: () -> Void = {}
    @ObservationIgnored var onRequest: (LinkRequest) -> Void = { _ in }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let server: LinkServer?
    @ObservationIgnored private let publisher: PhonePublisher?
    @ObservationIgnored private let storage: MainMacStorage
    @ObservationIgnored private let usageFile: OtherMacsUsageFile?
    @ObservationIgnored private let transport: (any MacTransport)?
    @ObservationIgnored private let changeEnds: Duration
    @ObservationIgnored private var mainMac: MainMacLink?
    /// Since when the main Mac can't be reached.
    @ObservationIgnored private var lostAt: Date?
    @ObservationIgnored private var macID: UUID?
    @ObservationIgnored private var publishedPort: Int?
    @ObservationIgnored private var publishedOrigin: String?
    @ObservationIgnored private var wakes: Task<Void, Never>?

    init(
        defaults: UserDefaults, server: LinkServer? = nil, publisher: PhonePublisher? = nil, dataFolder: URL? = nil,
        tailscaleApp: @escaping () -> URL? = { nil }, storage: MainMacStorage? = nil, usageFile: OtherMacsUsageFile? = nil,
        transport: (any MacTransport)? = nil,
        changeEnds: Duration = .seconds(220)
    ) {
        self.defaults = defaults
        self.server = server
        self.publisher = publisher
        self.dataFolder = dataFolder
        self.tailscaleApp = tailscaleApp
        self.storage = storage ?? .memory(defaults)
        self.usageFile = usageFile
        self.transport = transport
        self.changeEnds = changeEnds
        recordsHistory = defaults.bool(forKey: Self.historyKey)
        servesPhone = defaults.bool(forKey: Self.phoneKey)
        servesMacs = defaults.bool(forKey: Self.macsKey)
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
            dataFolder: program.dataFolder, tailscaleApp: { apps().first }, storage: .keychain(defaults),
            usageFile: OtherMacsUsageFile(url: program.dataFolder.deletingLastPathComponent().appendingPathComponent("OtherMacsUsage.json")),
            transport: MacURLSession())
    }

    // MARK: Running

    /// Whether anyone wants to know what changes here.
    var isReady: Bool { server?.ready != nil || (mainMac != nil && mainMacStatus != .removed) }

    func start(macID: UUID) {
        guard self.macID == nil else { return }
        self.macID = macID
        apply()
        if transport != nil, let main = storage.read() { follow(main) }
        guard publisher != nil else { return }
        wakes = Task { [weak self] in
            for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification).map({ _ in }) {
                self?.lookAgain()
                self?.mainMac?.look()
            }
        }
    }

    /// For quitting: the server and Tailscale's command end with their pipes, and nothing waits for them.
    func stop() {
        wakes?.cancel()
        mainMac?.stop()
        publisher?.closeNow()
        server?.closeNow()
    }

    private func apply() {
        guard let macID else { return }
        if !servesMacs, mainMac == nil { forgetUsage() }
        guard isServing || recordsHistory else {
            server?.stop()
            (devices, historySince) = ([], nil)
            return
        }
        server?.run(LinkHello(appVersion: AppInfo.version, macID: macID, macName: MacName.current, phone: servesPhone, macs: servesMacs))
    }

    /// Try Now: starts the server without waiting for its next turn.
    func tryServerNow() { apply() }

    func send(_ message: LinkMessage) {
        server?.send(message)
        mainMac?.send(message)
    }

    private func serverChanged() {
        problem = server?.problem
        guard let ready = server?.ready else {
            if mainMac == nil { show(LinkMacs()) }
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
        case .pairing(.code(let text, let guest, let expiresAt)):
            ended = nil
            code = PairingCode(code: text, guest: guest, expiresAt: Date(timeIntervalSince1970: TimeInterval(expiresAt)))
        case .pairing(.ended(let end)):
            endedGuest = code?.guest ?? endedGuest
            code = nil
            ended = end == .cancelled ? nil : end
            if end == .used { isAddingPhone = false }
        case .request(let request):
            onRequest(request)
        case .macs(let macs):
            show(macs)
        case .usage(let news):
            // After it was switched off, or on its way to another main Mac.
            guard servesMacs, mainMac == nil else { return }
            usageElsewhere.take(news)
            if news.isLast { usageDidChange() }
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
        server?.send(.publish(origin: origin))
    }

    /// Something about Tailscale may have changed.
    func lookAgain() { publisher?.look() }
    func tryAddressAgain() { publisher?.tryAgain() }
    func useAnotherAddress() { publisher?.useAnotherPort() }

    // MARK: Phones and Macs

    var phones: [LinkDevice] { devices.filter { $0.mac == nil } }
    var connectedMacs: [LinkDevice] { devices.filter { $0.mac != nil } }

    /// Only one code works at a time, so a new one takes the place of the last.
    func createCode(for guest: LinkGuest) {
        if guest == .mac { isAddingPhone = false }
        server?.send(.pairStart(guest))
    }

    func cancelCode() {
        isAddingPhone = false
        server?.send(.pairCancel)
    }

    private func cancelCode(for guest: LinkGuest) {
        if code?.guest == guest { cancelCode() }
    }

    /// The user has read how the last code ended.
    func dismissEnded() { ended = nil }

    func setCanChange(_ canChange: Bool, _ device: LinkDevice) { server?.send(.deviceRole(id: device.id, canChange: canChange)) }

    func remove(_ device: LinkDevice) { server?.send(.deviceRemove(id: device.id)) }

    /// What the QR code holds, and what connects a Mac. The page takes the code from the part after `#`, which never reaches a server.
    var pairingLink: String? {
        guard case .working(let origin) = address, let code else { return nil }
        return "\(origin)/#\(code.code)"
    }

    // MARK: The main Mac

    /// Connects this Mac to the one that made the link.
    func connect() async {
        guard let macID, let transport, !isConnecting else { return }
        guard let invitation = MainMacInvitation(typedLink) else {
            connectFailure = "This isn't a link from CrossBar. On the other Mac, go to Settings > Devices and click Add Mac."
            return
        }
        isConnecting = true
        connectFailure = nil
        defer { isConnecting = false }
        do {
            let main = try await MainMacLink.connect(invitation, macID: macID, macName: MacName.current, transport: transport)
            try storage.write(main)
            isEnteringLink = false
            // The others are connected to one Mac.
            servesMacs = false
            follow(main)
        } catch let error as MainMacError {
            connectFailure = error.message
        } catch {
            connectFailure = "CrossBar couldn't save the connection in the Keychain."
        }
    }

    func disconnect() {
        guard let leaving = mainMac else { return }
        mainMac = nil
        (mainMacName, mainMacStatus) = (nil, nil)
        storage.remove()
        show(LinkMacs())
        forgetUsage()
        usageFile?.remove()
        Task { await leaving.leave() }
    }

    private func follow(_ main: MainMac) {
        guard let transport else { return }
        mainMac?.stop()
        let saved = usageFile?.read(main: main.id)
        (usageElsewhere, macNames) = (saved?.usage ?? OtherMacsUsage(), saved?.names ?? [:])
        let link = MainMacLink(main: main, macName: MacName.current, usage: usageElsewhere, transport: transport) {
            AppLog.notice(.link, $0)
        }
        mainMac = link
        mainMacName = main.name
        link.didChange = { [weak self] in self?.mainMacChanged() }
        link.onWantsState = { [weak self] in self?.onReady() }
        link.onRequest = { [weak self] in self?.onRequest($0) }
        link.usageDidChange = { [weak self, weak link] in
            guard let self, let link, link === mainMac else { return }
            usageElsewhere = link.usage
            saveUsage()
            usageDidChange()
        }
        usageDidChange()
        mainMacChanged()
        link.start()
    }

    private func mainMacChanged() {
        guard let mainMac else { return }
        mainMacStatus = mainMac.status
        var macs = mainMac.macs
        if let name = macs.macs.first(where: { $0.id == mainMac.main.id })?.name { mainMacName = name }
        if mainMac.status == .connected {
            lostAt = nil
        } else {
            // Nothing is known about any of them now.
            let since = lostAt ?? Date()
            lostAt = since
            for index in macs.macs.indices where macs.macs[index].isOnline {
                macs.macs[index].isOnline = false
                macs.macs[index].lastSeenAt = Int(since.timeIntervalSince1970)
            }
        }
        show(macs)
    }

    // MARK: The usage of the other Macs

    private func saveUsage() {
        guard let mainMac else { return }
        usageFile?.write(.init(main: mainMac.main.id, names: macNames, usage: usageElsewhere))
    }

    private func forgetUsage() {
        guard usageElsewhere != OtherMacsUsage() else { return }
        usageElsewhere = OtherMacsUsage()
        usageDidChange()
    }

    // MARK: Changes on other Macs

    private func show(_ macs: LinkMacs) {
        if macs.macs != otherMacs { otherMacs = macs.macs }
        let names = macNames.merging(macs.macs.map { ($0.id, $0.name) }) { $1 }
        if names != macNames {
            macNames = names
            saveUsage()
            usageDidChange()
        }
        for (seat, change) in changesElsewhere {
            if let progress = macs.changes.first(where: { $0.id == change.id }) {
                changesElsewhere[seat] = progress.state == .done ? nil : OtherMacChange(id: change.id, account: change.account, progress: progress)
            } else if macs.macs.isEmpty {
                changesElsewhere[seat] = nil
            }
        }
    }

    func change(_ seat: OtherMacSeat, to account: AccountKey, confirmedSessions: Int? = nil) {
        guard changesElsewhere[seat]?.isOpen != true else { return }
        let id = UUID().uuidString.lowercased()
        changesElsewhere[seat] = OtherMacChange(id: id, account: account, progress: LinkChange(id: id, state: .waiting))
        send(.change(id: id, LinkWish(mac: seat.mac, app: seat.app, account: account, confirmedSessions: confirmedSessions)))
        // Whoever knew may have been started over since.
        Task { [weak self, changeEnds] in
            try? await Task.sleep(for: changeEnds)
            guard let self, let change = changesElsewhere[seat], change.id == id, change.isOpen else { return }
            changesElsewhere[seat]?.progress.state = .unknown
        }
    }

    /// The user has read how the change ended, or didn't agree to it.
    func dismissChange(_ seat: OtherMacSeat) { changesElsewhere[seat] = nil }
}
