import CrossBarMessages
import CrossBarSystem
import Foundation

/// Clocks further apart than this are set right.
private let clockDifference = 120

extension Int {
    /// Stops at the ends of the range, because a Mac's clock can show anything.
    fileprivate func clockMinus(_ other: Int) -> Int {
        let (difference, overflow) = subtractingReportingOverflow(other)
        return overflow ? (other < 0 ? .max : .min) : difference
    }
}

private func checkVersion(_ body: Data) throws {
    struct Version: Decodable { var `protocol`: Int }
    guard try JSON.read(Version.self, body).protocol == LinkProtocol.version else { throw Failure.otherVersion }
}

extension ServerState {
    /// `POST /api/v1/mac/pair`
    func connectMac(body: Data, now: Int) throws -> Reply {
        try checkVersion(body)
        let typed = try JSON.read(MacAPI.Pair.self, body)
        let id = typed.mac.id.lowercased()
        guard let macName = Self.macName(typed.mac.name), Secret.isUUID(id) else { throw Failure.badRequest }
        guard id != macID else { throw Failure.sameMac }
        guard hubPhase.destination == nil else { throw Failure.macsOff }
        guard case .mac = try enterCode(typed.code, isMac: true, now: now) else { throw Failure.internalError }
        let token = Secret.token()
        let device = Device(id: Secret.uuid(), name: macName, namedAt: typed.named_at ?? 0, mac: id, createdAt: now, lastSeenAt: now)
        try database.add(device, tokenHash: Secret.hash(token))
        log("connected Mac \(device.id.prefix(8))")
        try knowMacs()
        try sendDevices()
        return try .json(200, MacAPI.Paired(token: token, mac: .init(id: macID, name: name.name)))
    }

    /// Answers a connected Mac.
    func answerMac(_ route: MacRoute, device: Device, _ head: RequestHead, body: Data, now: Int) throws -> Reply {
        let mac = device.mac ?? ""
        settleMove(now: now)
        switch route {
        case .pair:
            // It goes without a token.
            throw Failure.internalError
        case .state:
            try takeReport(of: mac, device, body: body, now: now)
        case .read(let topic):
            return try database.news(topic, for: mac, after: head.parameter("after") ?? "").reply()
        case .store(let topic):
            try database.store(topic, StoredShared(body: body), mac: mac)
        case .updates:
            return try updates(for: mac, head, now: now)
        case .request(let id):
            try takeProgress(of: id, from: mac, body: body, now: now)
        case .change(let id):
            return try putChange(id, by: mac, body: body, now: now)
        case .leave:
            try remove(device.id)
        case .name:
            let named = try JSON.read(MacAPI.Rename.self, body)
            try rename(mac: named.mac, named.name, namedAt: nil, now: now)
        case .cancelInvitation:
            cancelCode()
        case .invite:
            return try invite(now: now)
        case .hub:
            let next = try JSON.read(MacAPI.Move.self, body)
            try moveHub(to: next.mac, now: now)
        case .archive:
            return try archive(for: mac, head, now: now)
        case .handOver:
            try handOver(from: device, body: body, now: now)
        case .giveUp:
            try giveUpMove(mac, body: body)
        }
        return try .json(200, [String: String]())
    }

    /// Notes that a Mac waits for news, which is what makes it online.
    func isWaiting(mac: String, now: Int) {
        others[mac]?.askedAt = now
    }

    /// Takes what a Mac says about itself. A part that is missing is unchanged.
    private func takeReport(of mac: String, _ device: Device, body: Data, now: Int) throws {
        try checkVersion(body)
        let message = try JSON.read(MacReportMessage.self, body)
        guard let macName = Self.macName(message.name.name) else { throw Failure.badRequest }
        let namedAt = message.name.namedAt
        // The name that was chosen last counts, wherever that was.
        let isNewer = namedAt >= device.namedAt
        if isNewer, macName != device.name || namedAt != device.namedAt {
            try database.renameDevice(device.id, macName, namedAt: namedAt)
            try sendDevices()
        }
        guard others[mac] != nil else { throw Failure.notFound }
        if isNewer { others[mac]?.name = LinkOwnName(name: macName, namedAt: namedAt) }
        others[mac]?.canMove = message.canMove
        if var accounts = message.report.accounts {
            var ahead = message.now.clockMinus(now)
            // A small change in transit time must not give the same reading a new timestamp.
            if let previous = others[mac]?.clockOffset, (-5...5).contains(ahead.clockMinus(previous)) {
                ahead = previous
            } else {
                others[mac]?.clockOffset = ahead
            }
            if ahead > clockDifference || ahead < -clockDifference {
                for index in accounts.indices {
                    accounts[index].fetchedAt = accounts[index].fetchedAt?.clockMinus(ahead)
                    accounts[index].expiresAt = accounts[index].expiresAt?.clockMinus(ahead)
                }
            }
            try database.record(accounts, mac: mac)
            others[mac]?.report.accounts = accounts
        }
        if message.report.isAll { others[mac]?.isKnown = true }
        if let seats = message.report.seats { others[mac]?.report.seats = seats }
        if let costs = message.report.costs { others[mac]?.report.costs = costs }
        if let count = message.report.sessionsWanted {
            others[mac]?.report.sessionsWanted = count
        } else if message.report.isAll {
            others[mac]?.report.sessionsWanted = 0
        }
    }

    /// What a Mac has to know, unless it knows it already.
    private func updates(for mac: String, _ head: RequestHead, now: Int) throws -> Reply {
        guard let other = others[mac] else { throw Failure.notFound }
        var news = MainMacNews(
            wantsState: !other.isKnown, macs: macsNews(for: mac, now: now), requests: requests.waiting(for: mac, now: now),
            usage: try database.revision(.usage, for: mac), sessions: try database.revision(.sessions, for: mac),
            sessionsWanted: sessionsWanted(now: now), own: other.name, takeOver: isNextHub(mac))
        let version = hex(Secret.hash(try JSON.encoder.encode(news)).prefix(8))
        if head.parameter("after") == version { return .nothingNew }
        news.version = version
        return try .json(200, news)
    }

    /// A Mac says that it starts a request, or how one ended.
    private func takeProgress(of id: String, from mac: String, body: Data, now: Int) throws {
        if (try? JSONDecoder().decode(MacAPI.Progress.self, from: body)) == .started {
            guard requests.approve(id, mac: mac, now: now) else { throw Failure.tooLate }
            return
        }
        let result = try JSON.read(LinkResult.self, body)
        if case .needsConfirmation(let sessions, _, _, _) = result, sessions < 0 { throw Failure.badRequest }
        requests.ended(id, result, mac: mac, now: now)
    }
}
