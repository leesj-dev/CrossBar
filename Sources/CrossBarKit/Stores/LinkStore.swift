import AppKit
import CrossBarAccounts
import CrossBarLink
import CrossBarSeats
import Foundation
import Observation

/// The limit history, the phone page and the other Macs. It starts and stops the server and keeps its address up, or
/// connects to the main Mac, the hub, whose server knows the other Macs. Made without a server it only remembers the
/// settings, so no test starts a server.
@MainActor
@Observable
final class LinkStore {
    nonisolated static let historyKey = "crossbar.link.history"
    nonisolated static let phoneKey = "crossbar.link.phone"
    private static let takeoverPhoneKey = "crossbar.link.takeoverPhone"
    private static let unfinishedTakeoverKey = "crossbar.link.unfinishedTakeover"
    nonisolated static let macsKey = "crossbar.link.macs"
    nonisolated static let portKey = "crossbar.link.servePort"
    nonisolated static let guestsKey = "crossbar.link.guests"
    nonisolated static let forwardsKey = "crossbar.link.forwards"
    nonisolated static let nameKey = "crossbar.link.macName"
    nonisolated static let namedAtKey = "crossbar.link.macNamedAt"

    /// A code that one more Mac can be connected with now.
    struct PairingCode: Equatable {
        let code: String
        let expiresAt: Date
    }

    /// A link that connects one more Mac to the hub.
    struct MacInvitation: Equatable {
        let link: String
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
            if !isAdopting {
                if takeover.phone != nil { takeover.phone = servesPhone }
                apply()
            }
        }
    }

    /// Whether other users of Tailscale may look at the web dashboard.
    var guestsMayView: Bool {
        didSet {
            guard guestsMayView != oldValue else { return }
            defaults.set(guestsMayView, forKey: Self.guestsKey)
            server?.send(.guestViews(guestsMayView))
        }
    }

    /// Makes this Mac the hub.
    var servesMacs: Bool {
        get { hub != .off }
        set { hub = newValue ? .serving : .off }
    }

    private enum Hub { case off, inviting, serving }
    private var hub: Hub {
        didSet {
            guard servesMacs != (oldValue != .off) else { return }
            defaults.set(servesMacs, forKey: Self.macsKey)
            guard !isAdopting else { return }
            cancelAnyCode()
            if servesMacs { forwards = false }
            apply()
        }
    }

    /// Whether this Mac was the hub, and still tells the Macs that were off where it is now.
    private(set) var forwards: Bool {
        didSet { if forwards != oldValue { defaults.set(forwards, forKey: Self.forwardsKey) } }
    }

    /// A Mac that is connected to a hub has no web dashboard of its own, because the hub's shows all the Macs. The
    /// choice is kept for when it isn't connected any more.
    var servesOwnPage: Bool { servesPhone && mainMac == nil && readingID == nil }

    /// Whether phones or other Macs can connect to this one.
    var isServing: Bool { servesOwnPage || servesMacs || forwards }

    private(set) var problem: LinkServer.Problem?
    private(set) var historySince: Date?
    private(set) var devices: [LinkDevice] = []
    private(set) var address = PhoneAddress.connecting
    /// Kept here rather than in the view, because the panel closes while the user copies the link.
    private(set) var code: PairingCode?
    /// Why there is no code any more, until the user has seen it.
    private(set) var ended: LinkPairing.End?

    /// The Macs beside this one, as they last reported.
    private(set) var otherMacs: [LinkMac] = []
    private(set) var changesElsewhere: [OtherMacSeat: OtherMacChange] = [:]
    /// What the other Macs used and their sessions, and what they are called.
    @ObservationIgnored var known = OtherMacsContent()
    @ObservationIgnored private(set) var macNames: [String: String] = [:]
    /// The Mac this one is connected to.
    private(set) var mainMacName: String?
    private(set) var mainMacStatus: MainMacLink.Status?
    /// The address of the hub, which is also that of its web dashboard, and whether that is on, once the hub has said.
    private(set) var hubOrigin: String?
    private(set) var hubServesPage: Bool?
    private(set) var isConnecting = false
    /// Why the last link didn't connect this Mac.
    private(set) var connectFailure: String?
    /// The name the user gave this Mac, and when. Nil while it goes by the computer's name.
    private(set) var chosenName: LinkOwnName?
    /// Whether Settings shows how to add a Mac.
    private(set) var isAddingMac = false
    /// The link that another Mac, the hub, made for this one to show.
    private(set) var invitationFromHub: MacInvitation?
    /// Why a Mac could not be added or renamed, or the hub not be moved.
    private(set) var macsFailure: String?
    /// The Mac that was just added.
    private(set) var addedMac: String?
    /// The hub on its way to another Mac, or why it didn't get there.
    private(set) var hubMove: LinkHubMove?
    @ObservationIgnored private var dismissedMove: String?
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
    /// How many of this Mac's sessions the others want to see.
    @ObservationIgnored private(set) var sessionsWanted = LinkSession.first {
        didSet { if sessionsWanted != oldValue { sessionsWantedDidChange() } }
    }
    @ObservationIgnored var sessionsWantedDidChange: () -> Void = {}
    /// How long this Mac keeps sending more sessions than anyone asks for. Dropping them changes most of the 256 groups,
    /// which all go out again when the Mac that asked wakes up, or the hub starts over.
    @ObservationIgnored var sessionsKeptFor: Duration = .seconds(600)
    @ObservationIgnored private var fewerSessions: (count: Int, task: Task<Void, Never>)?
    /// Called when `known` or `macNames` changed, or whether a Mac is online.
    @ObservationIgnored var knownDidChange: () -> Void = {}
    @ObservationIgnored var onRequest: (LinkRequest) -> Void = { _ in }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored let server: LinkServer?
    @ObservationIgnored private let publisher: PhonePublisher?
    @ObservationIgnored let storage: MainMacStorage
    @ObservationIgnored let otherMacsFile: OtherMacsFile?
    @ObservationIgnored private let transport: (any MacTransport)?
    @ObservationIgnored private let changeEnds: Duration
    @ObservationIgnored private(set) var mainMac: MainMacLink?
    /// The hub so far, until this Mac is connected to the new one.
    @ObservationIgnored var leaving: MainMacLink?
    /// While this Mac becomes the hub: what its server says is kept until it is one.
    var takeover = HubTakeOver() {
        didSet {
            if takeover.phone != oldValue.phone { defaults.set(takeover.phone, forKey: Self.takeoverPhoneKey) }
            if takeover.unfinished != oldValue.unfinished {
                defaults.set(takeover.unfinished?.rawValue, forKey: Self.unfinishedTakeoverKey)
            }
        }
    }
    /// Not while the old hub may have agreed and can still say so. A hub that is gone must not keep this Mac.
    var canDisconnect: Bool {
        // The token is needed to leave the hub, unless it can't be read.
        if readingID != nil { return cannotReadMainMac }
        guard takeover.phone != nil else { return true }
        return switch mainMacStatus {
        case .unreachable, .removed, .off, .otherVersion: takeover.phase == .waiting
        case .connecting, .connected, .moved, nil: false
        }
    }
    @ObservationIgnored var takeOverTiming = TakeOverTiming()
    /// Whether this Mac was a hub when CrossBar was opened, until the server says for which Macs.
    @ObservationIgnored private var wasHubBefore = false
    @ObservationIgnored private var isAdopting = false
    @ObservationIgnored private let computerName: String
    /// Since when the main Mac can't be reached.
    @ObservationIgnored private var lostAt: Date?
    @ObservationIgnored private var macID: UUID?
    @ObservationIgnored private var publishedPort: Int?
    @ObservationIgnored private var publishedOrigin: String?
    @ObservationIgnored private var publishedOwner: String?
    @ObservationIgnored var waitingToFollow: MainMac?
    @ObservationIgnored private var readingMainMac: Task<Void, Never>?
    private(set) var readingID: String?
    /// Whether the Keychain refused the token the last time.
    private(set) var cannotReadMainMac = false
    /// Whether other people have an account on this Mac.
    let isMacShared: Bool
    @ObservationIgnored private var wakes: Task<Void, Never>?

    init(
        defaults: UserDefaults, server: LinkServer? = nil, publisher: PhonePublisher? = nil, dataFolder: URL? = nil,
        tailscaleApp: @escaping () -> URL? = { nil }, storage: MainMacStorage? = nil, otherMacsFile: OtherMacsFile? = nil,
        transport: (any MacTransport)? = nil,
        changeEnds: Duration = .seconds(MacTiming.changeAnswer), computerName: String = MacName.current, isMacShared: Bool = false
    ) {
        self.isMacShared = isMacShared
        self.defaults = defaults
        self.server = server
        self.publisher = publisher
        self.dataFolder = dataFolder
        self.tailscaleApp = tailscaleApp
        self.storage = storage ?? .memory(defaults)
        self.otherMacsFile = otherMacsFile
        self.transport = transport
        self.changeEnds = changeEnds
        self.computerName = computerName
        recordsHistory = defaults.bool(forKey: Self.historyKey)
        servesPhone = defaults.bool(forKey: Self.phoneKey)
        guestsMayView = defaults.bool(forKey: Self.guestsKey)
        hub = defaults.bool(forKey: Self.macsKey) ? .serving : .off
        forwards = defaults.bool(forKey: Self.forwardsKey)
        chosenName = defaults.string(forKey: Self.nameKey).map { LinkOwnName(name: $0, namedAt: defaults.integer(forKey: Self.namedAtKey)) }
        server?.didChange = { [weak self] in self?.serverChanged() }
        server?.onEvent = { [weak self] in self?.receive($0) }
        publisher?.didChange = { [weak self] in self?.addressChanged() }
        publisher?.savedPort = { defaults.object(forKey: Self.portKey) as? Int }
        publisher?.savePort = { defaults.set($0, forKey: Self.portKey) }
    }

    /// The store of this Mac's real server and Tailscale. Only the app makes one, once it holds the single-instance
    /// lock.
    static func live(defaults: UserDefaults = .standard) -> LinkStore {
        let folders = ServerFolders.live()
        let apps: @Sendable () -> [URL] = {
            Tailscale.bundleIdentifiers.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
        }
        return LinkStore(
            defaults: defaults,
            server: LinkServer(folders: folders) { AppLog.notice(.link, $0) },
            publisher: PhonePublisher(tailscale: .live(apps: apps)) { AppLog.notice(.link, $0) },
            dataFolder: folders.dataFolder, tailscaleApp: { apps().first }, storage: .keychain(defaults),
            otherMacsFile: OtherMacsFile(url: folders.dataFolder.deletingLastPathComponent().appendingPathComponent("OtherMacsUsage.json")),
            transport: MacURLSession(), isMacShared: OtherUsers.exist())
    }

    // MARK: Running

    /// Whether anyone wants to know what changes here.
    var isReady: Bool { server?.ready != nil || (mainMac != nil && mainMacStatus != .removed) }
    /// Whether the titles of this Mac's sessions may go out: only when there can be another Mac.
    var sharesSessions: Bool { isReady && (servesMacs || mainMac != nil) }

    func start(macID: UUID) {
        guard self.macID == nil else { return }
        self.macID = macID
        wasHubBefore = servesMacs
        let unfinished = defaults.string(forKey: Self.unfinishedTakeoverKey).flatMap(HubTakeOver.Unfinished.init)
        if transport != nil, let saved = storage.saved {
            let phone = defaults.object(forKey: Self.takeoverPhoneKey) as? Bool
            if phone != nil { takeover = HubTakeOver(phase: .waiting, phone: phone, agreed: unfinished == .move) }
            restore(saved)
        }
        if unfinished == .copy, takeover.phase == .idle {
            takeover.phase = .discarding
            retryDiscard()
        }
        apply()
        guard publisher != nil else { return }
        wakes = Task { [weak self] in
            for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification).map({ _ in }) {
                self?.lookAgain()
                self?.mainMac?.look()
            }
        }
    }

    /// For quitting: the server and Tailscale's command are told to end, and nothing waits for them.
    func stop() {
        wakes?.cancel()
        readingMainMac?.cancel()
        takeover.task?.cancel()
        fewerSessions?.task.cancel()
        leaving?.stop()
        mainMac?.stop()
        publisher?.closeNow()
        server?.closeNow()
    }

    func apply() {
        guard macID != nil, takeover.phase == .idle else { return }
        problem = server?.problem
        if !servesMacs, mainMac == nil, readingID == nil { forgetKnown() }
        guard isServing || recordsHistory else {
            server?.stop()
            (devices, historySince) = ([], nil)
            return
        }
        server?.run(hello(phone: servesOwnPage, macs: servesMacs || forwards, forwards: forwards))
    }

    func hello(phone: Bool, macs: Bool, forwards: Bool) -> LinkHello {
        LinkHello(
            appVersion: AppInfo.version, macID: macID ?? UUID(), macName: ownName, phone: phone, macs: macs,
            namedAt: chosenName?.namedAt ?? 0, forwards: forwards)
    }

    /// Notes what this Mac is from now on, without starting anything over.
    func adopt(phone: Bool, macs: Bool, forwards: Bool) {
        isAdopting = true
        defer { isAdopting = false }
        (servesPhone, servesMacs) = (phone, macs)
        self.forwards = forwards
    }

    func discardFailed() {
        if problem == nil { problem = .keepsEnding }
    }

    /// Try Now: starts the server without waiting for its next turn.
    func tryServerNow() {
        if takeover.phase == .discarding { retryDiscard() } else { apply() }
    }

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
        (publishedOrigin, publishedOwner) = (nil, nil)
        if let port = ready.port { publisher?.publish(port: port) }
    }

    func receive(_ event: LinkEvent) {
        switch event {
        case .ready:
            server?.send(.guestViews(guestsMayView))
            if takeover.keepsCopy { takeover.ready = true }
            if mainMac == nil { wantSessions(LinkSession.first) }
            // The server may have been greeted with an earlier name.
            if let chosenName, let ownID { server?.send(.rename(mac: ownID, chosenName.name, namedAt: chosenName.namedAt)) }
            onReady()
        case .devices(let devices):
            self.devices = devices
            // A Mac that is removed learns it from the server, which therefore runs until CrossBar is opened again.
            if takeover.phase == .idle, connectedMacs.isEmpty, forwards || (wasHubBefore && !isAddingMac) { stopServingMacs() }
            wasHubBefore = false
        case .pairing(.code(let text, let expiresAt)):
            ended = nil
            code = PairingCode(code: text, expiresAt: Date(timeIntervalSince1970: TimeInterval(expiresAt)))
        case .pairing(.ended(let end)):
            codeEnded(end)
        case .request(let request):
            onRequest(request)
        case .macs(let macs):
            if takeover.keepsCopy { copied(macs) } else if mainMac == nil { show(macs) }
        case .renamed(let name):
            adopt(name)
        case .moved(let hub):
            handedOver(to: hub)
        case .usage(let news):
            if takeover.keepsCopy { return takeover.known.usage.take(news) }
            // After it was switched off, or on its way to another main Mac.
            guard servesMacs, mainMac == nil else { return }
            known.usage.take(news)
            if news.isLast { knownDidChange() }
        case .sessions(let news):
            if takeover.keepsCopy { return takeover.known.sessions.take(news) }
            guard servesMacs, mainMac == nil else { return }
            known.sessions.take(news)
            if news.isLast { knownDidChange() }
        case .sessionsWanted(let count):
            if takeover.keepsCopy { takeover.sessionsWanted = count } else if mainMac == nil { wantSessions(count) }
        }
    }

    private func wantSessions(_ count: Int) {
        guard count < sessionsWanted else {
            fewerSessions?.task.cancel()
            fewerSessions = nil
            sessionsWanted = count
            return
        }
        guard fewerSessions == nil else {
            fewerSessions?.count = count
            return
        }
        fewerSessions = (count, Task { [weak self, sessionsKeptFor] in
            try? await Task.sleep(for: sessionsKeptFor)
            guard !Task.isCancelled, let self, let fewer = fewerSessions else { return }
            fewerSessions = nil
            sessionsWanted = fewer.count
        })
    }

    private func codeEnded(_ end: LinkPairing.End) {
        // Another Mac showed that code.
        guard code != nil else { return }
        code = nil
        ended = end == .cancelled ? nil : end
        if end != .cancelled {
            isAddingMac = false
            if hub == .inviting { servesMacs = end == .used }
        }
    }

    // MARK: Address

    private func addressChanged() {
        guard let publisher else { return }
        address = publisher.address
        var origin: String?
        if case .working(let url) = address { origin = url }
        let owner = origin == nil ? nil : publisher.owner
        guard origin != publishedOrigin || owner != publishedOwner else { return }
        (publishedOrigin, publishedOwner) = (origin, owner)
        server?.send(.publish(origin: origin, owner: owner))
        makeInvitation()
    }

    /// Something about Tailscale may have changed.
    func lookAgain() { publisher?.look() }
    func tryAddressAgain() { publisher?.tryAgain() }
    func useAnotherAddress() { publisher?.useAnotherPort() }

    // MARK: Macs

    var onlineMacs: Set<String> { Set(otherMacs.filter(\.isOnline).map(\.id)) }
    var connectedMacs: [LinkDevice] { devices.filter { $0.mac != nil } }

    /// Only one code works at a time, so a new one takes the place of the last.
    func createCode() { server?.send(.pairStart) }

    func cancelCode() { server?.send(.pairCancel) }

    private func cancelAnyCode() {
        if code != nil { cancelCode() }
    }

    /// The user has read how the last code ended.
    func dismissEnded() { ended = nil }

    func remove(_ device: LinkDevice) { server?.send(.deviceRemove(id: device.id)) }

    /// What connects a Mac. The code is after `#`, which never reaches a server.
    var pairingLink: String? {
        guard case .working(let origin) = address, let code else { return nil }
        return "\(origin)/#\(code.code)"
    }

    // MARK: Names

    var ownID: String? { macID?.uuidString.lowercased() }
    var ownName: String { chosenName?.name ?? computerName }

    /// The Mac that the others are connected to. Nil while there is only this one.
    var hubID: String? { mainMac?.main.id ?? readingID ?? (servesMacs && !connectedMacs.isEmpty ? ownID : nil) }

    /// Whether names of other Macs, links and the hub can be changed from here now.
    var canManageMacs: Bool { mainMac == nil ? readingID == nil && server?.ready != nil : mainMacStatus == .connected && mainMac?.isCurrent == true }

    func rename(_ mac: String?, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        macsFailure = nil
        if mac == nil || mac == ownID {
            guard name != ownName else { return }
            adopt(LinkOwnName(name: name, namedAt: max(Int(Date().timeIntervalSince1970), (chosenName?.namedAt ?? 0) + 1)))
            if let chosenName, let ownID { server?.send(.rename(mac: ownID, name, namedAt: chosenName.namedAt)) }
        } else if let mac {
            manage({ try await $0.rename(mac: mac, name) }, here: .rename(mac: mac, name, namedAt: nil))
        }
    }

    /// The name that was chosen last counts, wherever that was.
    func adopt(_ name: LinkOwnName) {
        guard name.namedAt > chosenName?.namedAt ?? 0 else { return }
        chosenName = name
        defaults.set(name.name, forKey: Self.nameKey)
        defaults.set(name.namedAt, forKey: Self.namedAtKey)
        mainMac?.rename(name)
    }

    /// Asks the hub, which can be this Mac.
    private func manage(_ ask: @escaping (MainMacLink) async throws -> Void, here message: LinkMessage) {
        guard let mainMac else {
            server?.send(message)
            return
        }
        Task {
            do { try await ask(mainMac) } catch { macsFailure = error.localizedDescription }
        }
    }

    // MARK: Adding Macs

    var macInvitation: MacInvitation? {
        if let invitationFromHub { return invitationFromHub }
        guard let code, let pairingLink else { return nil }
        return MacInvitation(link: pairingLink, expiresAt: code.expiresAt)
    }

    /// Makes a link. The first Mac that adds another one becomes the hub.
    func addMac() {
        guard readingID == nil, takeover.phase != .discarding else { return }
        (isAddingMac, macsFailure, addedMac, ended) = (true, nil, nil, nil)
        guard let mainMac else {
            if servesMacs {
                makeInvitation()
            } else {
                hub = .inviting
            }
            return
        }
        Task {
            do {
                let (link, expiresAt) = try await mainMac.invite()
                guard isAddingMac else { return await mainMac.cancelInvitation() }
                let end = Date(timeIntervalSince1970: TimeInterval(expiresAt))
                let invitation = MacInvitation(link: link, expiresAt: end)
                invitationFromHub = invitation
                try? await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow)))
                guard invitationFromHub == invitation else { return }
                (isAddingMac, invitationFromHub, macsFailure) = (false, nil, "The link expired.")
            } catch {
                (isAddingMac, macsFailure) = (false, error.localizedDescription)
            }
        }
    }

    /// Once this Mac has an address.
    private func makeInvitation() {
        guard isAddingMac, mainMac == nil, code == nil, case .working = address else { return }
        createCode()
    }

    func cancelAddingMac() {
        isAddingMac = false
        isEnteringLink = false
        if let mainMac {
            if invitationFromHub != nil { Task { await mainMac.cancelInvitation() } }
            invitationFromHub = nil
        } else {
            cancelAnyCode()
            if hub == .inviting { servesMacs = false }
        }
    }

    /// No Mac is left that needs this one.
    private func stopServingMacs() {
        let wasRunning = servesMacs || forwards
        adopt(phone: servesPhone, macs: false, forwards: false)
        if wasRunning { apply() }
    }

    // MARK: Moving the hub

    /// Makes a Mac the hub. It takes over by itself, and every Mac hears how that goes.
    func moveHub(to mac: String) {
        macsFailure = nil
        manage({ try await $0.moveHub(to: mac) }, here: .moveHub(to: mac))
    }

    /// The user has read what is written under the Macs.
    func dismissMacsNote() {
        (macsFailure, addedMac) = (nil, nil)
        if let hubMove, hubMove.problem != nil {
            dismissedMove = hubMove.id
            self.hubMove = nil
        }
    }

    // MARK: The main Mac

    private func restore(_ saved: MainMacStorage.Saved) {
        let id = saved.id.uuidString.lowercased()
        (readingID, mainMacName, mainMacStatus) = (id, saved.name, .connecting)
        let cached = otherMacsFile?.read(main: id)
        (known, macNames) = (cached?.known ?? OtherMacsContent(), cached?.names ?? [:])
        knownDidChange()
        readingMainMac = Task { [weak self] in
            var delay = 1
            while !Task.isCancelled, let self, readingID == id {
                do {
                    let main = try await storage.read(saved)
                    guard !Task.isCancelled, readingID == id else { return }
                    didRead(main)
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    cannotReadMainMac = true
                    try? await Task.sleep(for: .seconds(delay))
                    delay = min(delay * 2, 60)
                }
            }
        }
    }

    private func didRead(_ main: MainMac) {
        (readingID, cannotReadMainMac) = (nil, false)
        follow(main, known: known)
        if takeover.agreed, let mainMac { resumeTakingOver(from: mainMac) }
        if let waitingToFollow {
            self.waitingToFollow = nil
            handedOver(to: waitingToFollow)
        }
    }

    /// Connects this Mac to the one that made the link.
    func connect() async {
        guard let macID, let transport, readingID == nil, !isConnecting else { return }
        guard let invitation = MainMacInvitation(typedLink) else {
            connectFailure = "This isn't a link from CrossBar. On the other Mac, go to Settings > Devices and click Add Mac."
            return
        }
        isConnecting = true
        connectFailure = nil
        defer { isConnecting = false }
        do {
            let main = try await MainMacLink.connect(
                invitation, macID: macID, macName: ownName, namedAt: chosenName?.namedAt ?? 0, transport: transport)
            do {
                try storage.write(main)
            } catch {
                await MainMacLink(main: main, macName: ownName, transport: transport).leave()
                throw error
            }
            isEnteringLink = false
            isAddingMac = false
            // The others are connected to one Mac.
            servesMacs = false
            follow(main)
            apply()
        } catch let error as MainMacError {
            connectFailure = error.message
        } catch {
            connectFailure = "CrossBar couldn't save the connection in the Keychain."
        }
    }

    func disconnect() {
        guard canDisconnect, mainMac != nil || readingID != nil else { return }
        readingMainMac?.cancel()
        if readingID != nil, let saved = storage.saved, let transport {
            cannotReadMainMac = false
            readingMainMac = Task {
                let main = try? await storage.read(saved)
                guard !Task.isCancelled else { return }
                guard let main, !main.token.isEmpty else { return disconnect(from: nil) }
                // This Mac is the hub once it has the last copy, and leaves that one then.
                if takeover.agreed { return didRead(main) }
                disconnect(from: MainMacLink(main: main, macName: ownName, transport: transport))
            }
        } else {
            disconnect(from: mainMac)
        }
    }

    private func disconnect(from old: MainMacLink?) {
        if takeover.agreed {
            // The other Macs are on their way here, so without the last copy from the hub so far this Mac takes its place.
            takeover.task?.cancel()
            (readingID, cannotReadMainMac, waitingToFollow) = (nil, false, nil)
            settleAsHub(phone: takeover.phone ?? servesPhone)
            apply()
            if let old { Task { await old.leaveMoved() } }
            return
        }
        let cancelling = takeover.keepsCopy
        if cancelling {
            discardCopy()
            old?.stop()
        }
        (readingID, cannotReadMainMac, waitingToFollow) = (nil, false, nil)
        leaveMainMac()
        storage.remove()
        show(LinkMacs())
        forgetKnown()
        otherMacsFile?.remove()
        apply()
        guard let old else { return }
        Task {
            if cancelling { await old.giveUp("The Mac disconnected.") }
            await old.leave()
        }
    }

    func leaveMainMac() {
        mainMac = nil
        (hubOrigin, hubServesPage) = (nil, nil)
        (mainMacName, mainMacStatus, isAddingMac, invitationFromHub) = (nil, nil, false, nil)
    }

    /// `known` is what the hub so far said, when this one takes its place.
    func follow(_ main: MainMac, known: OtherMacsContent? = nil) {
        guard let transport else { return }
        mainMac?.stop()
        if let known {
            self.known = known
        } else {
            let saved = otherMacsFile?.read(main: main.id)
            (self.known, macNames) = (saved?.known ?? OtherMacsContent(), saved?.names ?? [:])
        }
        let link = MainMacLink(
            main: main, macName: ownName, namedAt: chosenName?.namedAt ?? 0, known: self.known, transport: transport
        ) {
            AppLog.notice(.link, $0)
        }
        mainMac = link
        mainMacName = main.name
        hubOrigin = main.origin
        link.didChange = { [weak self] in self?.mainMacChanged() }
        link.onWantsState = { [weak self] in self?.onReady() }
        link.onRequest = { [weak self] in self?.onRequest($0) }
        link.onName = { [weak self] in self?.adopt($0) }
        link.onTakeOver = { [weak self] in self?.takeOver($0) }
        link.onMoved = { [weak self, weak link] hub in
            guard let self, let link else { return }
            hubMoved(from: link, to: hub)
        }
        link.onSessionsWanted = { [weak self] in self?.wantSessions($0) }
        link.knownDidChange = { [weak self, weak link] in
            guard let self, let link, link === mainMac else { return }
            self.known = link.known
            saveKnown()
            knownDidChange()
        }
        knownDidChange()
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
            if takeover.phase == .waiting, macs.move == nil || macs.move?.problem != nil {
                discardCopy()
            }
            if let old = leaving {
                leaving = nil
                Task { await old.leaveMoved() }
            }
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

    // MARK: What the other Macs told

    private func saveKnown() {
        guard let mainMac else { return }
        otherMacsFile?.write(.init(main: mainMac.main.id, names: macNames, known: known))
    }

    private func forgetKnown() {
        guard known != OtherMacsContent() else { return }
        known = OtherMacsContent()
        knownDidChange()
    }

    // MARK: Changes on other Macs

    func show(_ macs: LinkMacs) {
        // A new link knows nothing yet, which says nothing about the dashboard.
        if let page = macs.page, mainMac != nil { hubServesPage = page }
        if invitationFromHub != nil, let new = macs.macs.first(where: { mac in !otherMacs.contains { $0.id == mac.id } }) {
            (isAddingMac, invitationFromHub, addedMac) = (false, nil, new.name)
        }
        let online = onlineMacs
        if macs.macs != otherMacs { otherMacs = macs.macs }
        let move = macs.move?.id == dismissedMove ? nil : macs.move
        if move != hubMove { hubMove = move }
        let names = macNames.merging(macs.macs.map { ($0.id, $0.name) }) { $1 }
        if names != macNames {
            macNames = names
            saveKnown()
            knownDidChange()
        } else if online != onlineMacs {
            knownDidChange()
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
