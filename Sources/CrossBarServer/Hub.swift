import CrossBarMessages
import Foundation

/// A move under way, or how the last one failed.
struct HubMove {
    var shown: LinkHubMove
    /// When it has failed unless the new hub was heard from.
    var until: Int
}

/// Where the hub is now.
struct MovedHub: Codable, Equatable {
    var id: String
    var name: String
    var origin: String
    /// What this Mac connects to it with, until the app has it.
    var token: String?
}

/// How long the new hub may be silent.
private let moveWithin = 300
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
        guard let (found, at) = try database.movedHub() else { return }
        let isTold = found.token == nil
        if servesMacs, !forwards, isTold {
            // The user made this Mac a hub of its own again.
            return try database.startOver()
        }
        if now >= at.stoppingPlus(forwardFor), isTold {
            for device in try database.devices() where device.mac != nil {
                try database.removeDevice(device.id)
            }
        }
        moved = found
        tellMoved()
    }

    private func tellMoved() {
        guard let moved, let token = moved.token else { return }
        events.append(.moved(MainMac(origin: moved.origin, id: moved.id, name: moved.name, token: token)))
    }

    /// The app has connected this Mac to the new hub.
    func followed() throws {
        moved?.token = nil
        try database.connection.run("UPDATE moved SET token = NULL")
    }

    // MARK: On the hub so far

    /// Throws a `Failure`.
    func moveHub(to mac: String, now: Int) throws {
        settleMove(now: now)
        if let hubMove, hubMove.shown.problem == nil { throw Failure.alreadyMoving }
        guard let other = others[mac] else { throw Failure.notFound }
        guard other.isOnline(now: now) else { throw Failure.offline }
        guard other.canMove, !others.values.contains(where: { $0.isOnline(now: now) && !$0.canMove }) else { throw Failure.oldVersion }
        log("moving the hub")
        hubMove = HubMove(shown: LinkHubMove(id: Secret.uuid(), to: mac), until: now.stoppingPlus(moveWithin))
    }

    /// This Mac's user moves the hub. The app learns from `macs` how it goes.
    func moveHubFromHere(to mac: String, now: Int) {
        do {
            try moveHub(to: mac, now: now)
        } catch {
            let failure = error as? Failure ?? .internalError
            guard failure != .alreadyMoving else { return }
            hubMove = HubMove(shown: LinkHubMove(id: Secret.uuid(), to: mac, problem: failure.text), until: now)
        }
    }

    func settleMove(now: Int) {
        guard let hubMove, hubMove.shown.problem == nil, now >= hubMove.until else { return }
        self.hubMove?.shown.problem = "That Mac didn't finish. The hub is where it was."
    }

    /// Whether the hub is on its way to this Mac.
    func isNextHub(_ mac: String) -> Bool {
        hubMove.map { $0.shown.to == mac && $0.shown.problem == nil } ?? false
    }

    /// Only the next hub gets a copy, also once more after it has taken over.
    private func checkNextHub(_ mac: String, now: Int) throws {
        settleMove(now: now)
        if moved?.id == mac { return }
        guard isNextHub(mac) else { throw Failure.notMoving }
        hubMove?.until = now.stoppingPlus(moveWithin)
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
        struct Offer: Decodable { var origin, token: String }
        let mac = device.mac ?? ""
        try checkNextHub(mac, now: now)
        // The answer to the first time was lost.
        if moved != nil { return }
        let offer = try JSON.read(Offer.self, body)
        guard Self.publishedHost(offer.origin) != nil else { throw Failure.badRequest }
        let hub = MovedHub(id: mac, name: device.name, origin: offer.origin, token: offer.token)
        try database.connection.run(
            "INSERT INTO moved(id, name, origin, token, at) VALUES (?1, ?2, ?3, ?4, ?5)",
            [hub.id, hub.name, hub.origin, hub.token, now])
        log("the hub has moved")
        moved = hub
        hubMove = nil
        cancelCode()
        tellMoved()
    }

    /// The other Mac can't be the hub.
    func giveUpMove(_ mac: String, body: Data) throws {
        struct Reason: Decodable { var message: String }
        let reason = try JSON.read(Reason.self, body)
        if isNextHub(mac) { hubMove?.shown.problem = reason.message }
    }

    /// What every Mac gets once the hub is elsewhere. Nil before that.
    func movedAnswer() throws -> Reply? {
        struct Elsewhere: Encodable {
            var code = "moved"
            var error = "The hub is another Mac now."
            var hub: MovedHub
        }
        guard var hub = moved else { return nil }
        hub.token = nil
        return try .json(410, Elsewhere(hub: hub))
    }

    // MARK: On the next hub

    func beginTakingOver(from hub: MovedHub, now: Int) throws {
        try database.startOver()
        moved = nil
        hubMove = nil
        let token = Secret.token()
        let device = Device(id: Secret.uuid(), name: hub.name, mac: hub.id, createdAt: now, lastSeenAt: now)
        try database.add(device, tokenHash: Secret.hash(token))
        try knowMacs()
        events.append(.takingOver(.begun(token: token)))
    }

    /// `archive` is the JSON that the hub so far sent.
    func takePage(_ archive: Data) throws {
        guard let page = try? HubArchive(page: archive) else {
            return log("skipped a message that can't be read")
        }
        for mac in page.macs where mac.id != macID {
            guard let hash = Secret.unhex(mac.tokenHash), try database.device(tokenHash: hash) == nil else { continue }
            let device = Device(
                id: Secret.uuid(), name: mac.name, namedAt: mac.namedAt, mac: mac.id, createdAt: mac.createdAt, lastSeenAt: mac.lastSeenAt)
            try database.add(device, tokenHash: hash)
        }
        if !page.macs.isEmpty { try knowMacs() }
        try database.takeHistory(page, own: macID)
        events.append(.takingOver(.tookPage))
        if page.next == nil { try sendDevices() }
    }

    func stopTakingOver() throws {
        try database.startOver()
        try knowMacs()
        try sendDevices()
    }

    // MARK: Adding Macs from any of them

    /// Makes a code for one more Mac.
    func invite(now: Int) throws -> Reply {
        struct Invitation: Encodable {
            var code: String
            var expires_at: Int
        }
        expireCode(now: now)
        // The app shows the code before, which ends now.
        cancelCode()
        let code = codes.start(.mac, now: now)
        return try .json(200, Invitation(code: code.text, expires_at: code.expiresAt))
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
