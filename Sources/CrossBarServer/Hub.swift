import CrossBarMessages
import Foundation

enum HubPhase {
    case here
    case moving(id: String, to: String, until: Int)
    case failed(id: String, to: String, problem: String)
    case moved(MacAPI.Hub)
    case forwarding(MacAPI.Hub)

    var shown: LinkHubMove? {
        switch self {
        case .moving(let id, let mac, _): LinkHubMove(id: id, to: mac)
        case .failed(let id, let mac, let problem): LinkHubMove(id: id, to: mac, problem: problem)
        case .here, .moved, .forwarding: nil
        }
    }

    var destination: MacAPI.Hub? {
        switch self {
        case .moved(let hub), .forwarding(let hub): hub
        case .here, .moving, .failed: nil
        }
    }
}

/// How long the way to the new hub is kept for Macs that were off.
private let forwardFor = 30 * 86_400
/// The last copy goes back this far before the first one, because a reading can arrive late.
private let lateReading = 86_400

extension Int {
    /// Stops at the end of the range, because stored times and names' times came from other Macs.
    fileprivate func stoppingPlus(_ more: Int) -> Int {
        let (sum, overflow) = addingReportingOverflow(more)
        return overflow ? (more > 0 ? .max : .min) : sum
    }
}

extension ServerState {
    /// Looks up where the hub went, once this server starts. `forwards` says that the app knows it.
    func findMoved(forwards: Bool, now: Int) throws {
        guard let (found, token, at) = try database.movedHub() else { return }
        let isTold = token == nil
        if servesMacs, !forwards, isTold {
            // The user made this Mac a hub of its own again.
            return try database.startOver()
        }
        if now >= at.stoppingPlus(forwardFor), isTold {
            for device in try database.devices() where device.mac != nil {
                try database.removeDevice(device.id)
            }
        }
        if let token {
            moved(to: found, token: token)
        } else {
            hubPhase = .forwarding(found)
        }
    }

    private func moved(to hub: MacAPI.Hub, token: String) {
        hubPhase = .moved(hub)
        events.append(.moved(MainMac(origin: hub.origin, id: hub.id, name: hub.name, token: token)))
    }

    /// The app has connected this Mac to the new hub.
    func followed() throws {
        guard case .moved(let hub) = hubPhase else { return }
        try database.connection.run("UPDATE moved SET token = NULL")
        hubPhase = .forwarding(hub)
    }

    // MARK: On the hub so far

    /// Throws a `Failure`.
    func moveHub(to mac: String, now: Int) throws {
        settleMove(now: now)
        switch hubPhase {
        case .here, .failed: break
        case .moving, .moved, .forwarding: throw Failure.alreadyMoving
        }
        guard let other = others[mac] else { throw Failure.notFound }
        guard other.isOnline(now: now) else { throw Failure.offline }
        guard other.canMove, !others.values.contains(where: { $0.isOnline(now: now) && !$0.canMove }) else { throw Failure.oldVersion }
        log("moving the hub")
        hubPhase = .moving(id: Secret.uuid(), to: mac, until: now.stoppingPlus(MacTiming.move))
    }

    /// This Mac's user moves the hub. The app learns from `macs` how it goes.
    func moveHubFromHere(to mac: String, now: Int) {
        do {
            try moveHub(to: mac, now: now)
        } catch {
            let failure = error as? Failure ?? .internalError
            guard failure != .alreadyMoving else { return }
            hubPhase = .failed(id: Secret.uuid(), to: mac, problem: failure.text)
        }
    }

    func settleMove(now: Int) {
        guard case .moving(let id, let mac, let until) = hubPhase, now >= until else { return }
        hubPhase = .failed(id: id, to: mac, problem: "That Mac didn't finish. The hub is where it was.")
    }

    /// Whether the hub is on its way to this Mac.
    func isNextHub(_ mac: String) -> Bool {
        if case .moving(_, mac, _) = hubPhase { true } else { false }
    }

    /// Only the next hub gets a copy, also once more after it has taken over.
    private func checkNextHub(_ mac: String, now: Int) throws {
        settleMove(now: now)
        if hubPhase.destination?.id == mac { return }
        guard case .moving(let id, mac, _) = hubPhase else { throw Failure.notMoving }
        hubPhase = .moving(id: id, to: mac, until: now.stoppingPlus(MacTiming.move))
    }

    /// `after` is the place where the part before stopped, `since` the time of the oldest reading wanted.
    func archive(for mac: String, _ head: RequestHead, now: Int) throws -> Reply {
        try checkNextHub(mac, now: now)
        let since = head.parameter("since").flatMap { Int($0) }.map { $0.stoppingPlus(-lateReading) } ?? .min
        let after = head.parameter("after") ?? ""
        let numbers = after.split(separator: ".", omittingEmptySubsequences: false).dropFirst().compactMap { Int($0) }
        var archive = HubArchive(phone: servesPhones)
        let start = String(decoding: after.utf8.prefix(1), as: UTF8.self)
        if start == "u", numbers.count == 1 {
            let (usage, next) = try database.copiedDays(.usage, after: numbers[0])
            archive.usage = usage
            archive.next = try next.map { "u.\($0)" } ?? (database.hasSessions() ? "t.0" : nil)
        } else if start == "t", numbers.count == 1 {
            let (sessions, next) = try database.copiedDays(.sessions, after: numbers[0])
            archive.sessions = sessions
            archive.next = next.map { "t.\($0)" }
        } else {
            var place = (series: 0, time: 0)
            if start == "s", numbers.count == 2 {
                place = (numbers[0], numbers[1])
            } else if start.isEmpty, numbers.isEmpty {
                archive.macs = try database.copiedMacs().filter { $0.id != mac }
            } else {
                throw Failure.badRequest
            }
            let (samples, next) = try database.copiedSamples(after: place, since: since)
            archive.samples = samples
            archive.next = next.map { "s.\($0.series).\($0.time)" } ?? "u.0"
        }
        return try archive.reply()
    }

    /// The other Mac is the hub from here on.
    func handOver(from device: Device, body: Data, now: Int) throws {
        let mac = device.mac ?? ""
        try checkNextHub(mac, now: now)
        // The answer to the first time was lost.
        if hubPhase.destination != nil { return }
        let offer = try JSON.read(MacAPI.Offer.self, body)
        guard Self.publishedHost(offer.origin) != nil else { throw Failure.badRequest }
        let hub = MacAPI.Hub(id: mac, name: device.name, origin: offer.origin)
        try database.connection.run(
            "INSERT INTO moved(id, name, origin, token, at) VALUES (?1, ?2, ?3, ?4, ?5)",
            [hub.id, hub.name, hub.origin, offer.token, now])
        log("the hub has moved")
        cancelCode()
        moved(to: hub, token: offer.token)
    }

    /// The other Mac can't be the hub.
    func giveUpMove(_ mac: String, body: Data) throws {
        let reason = try JSON.read(MacAPI.GiveUp.self, body)
        if case .moving(let id, mac, _) = hubPhase {
            hubPhase = .failed(id: id, to: mac, problem: reason.message)
        }
    }

    func movedAnswer() throws -> Reply? {
        guard let hub = hubPhase.destination else { return nil }
        return try .json(410, MacAPI.Refusal(code: MacCode.moved, error: "The hub is another Mac now.", hub: hub))
    }

    // MARK: On the next hub

    func beginTakingOver(id: String, name: String, now: Int) throws -> String {
        try database.startOver()
        hubPhase = .here
        departed.removeAll()
        let token = Secret.token()
        let device = Device(id: Secret.uuid(), name: name, mac: id, createdAt: now, lastSeenAt: now, came: false)
        try database.add(device, tokenHash: Secret.hash(token))
        try knowMacs()
        return token
    }

    func takePage(_ archive: Data, firstFrom hub: String?) throws {
        guard let page = try? HubArchive(page: archive) else {
            log("skipped a message that can't be read")
            throw Failure.badRequest
        }
        let devices = try database.connection.transaction {
            if let hub { try database.copyMacs(page.macs, from: hub, excluding: departed.union([macID])) }
            let devices = try database.devices()
            if hub != nil { try keepHistory(of: devices) }
            let known = Set(others.filter { $0.value.isKnown }.keys).union([macID])
            try database.takeHistory(page, devices: devices, known: known)
            return devices
        }
        if hub != nil { knowMacs(devices) }
        if page.next == nil { events.append(.devices(devices.map(\.shown))) }
    }

    func stopTakingOver() throws {
        try database.startOver()
        try knowMacs()
        try sendDevices()
    }

    // MARK: Adding Macs from any of them

    /// Makes a code for one more Mac.
    func invite(now: Int) throws -> Reply {
        expireCode(now: now)
        // The app shows the code before, which ends now.
        cancelCode()
        let code = codes.start(.mac, now: now)
        return try .json(200, MacAPI.Invitation(code: code.text, expires_at: code.expiresAt))
    }

    // MARK: Names

    /// Gives a Mac a name that its user chose, here or on another one. It learns it from the news. Throws a `Failure`.
    func rename(mac: String, _ newName: String, namedAt: Int?, now: Int) throws {
        guard let newName = Self.macName(newName) else { throw Failure.badRequest }
        if mac == macID {
            name = LinkOwnName(name: newName, namedAt: namedAt ?? max(now, name.namedAt.stoppingPlus(1)))
            if namedAt == nil { events.append(.renamed(name)) }
            return
        }
        guard let other = others[mac] else { throw Failure.notFound }
        let chosen = max(now, other.name.namedAt.stoppingPlus(1))
        try database.renameDevice(other.device, newName, namedAt: chosen)
        others[mac]?.name = LinkOwnName(name: newName, namedAt: chosen)
        try sendDevices()
    }
}
