import CrossBarMessages
import Foundation

/// Everything the server knows while it runs, and what the app's messages do to it. It belongs to `LocalServer`, which
/// calls it from one thread at a time. Times are epoch seconds, and `now` is always handed in.
///
/// Requests come from other programs and Macs, and a trap here ends CrossBar: no index, unwrapping, conversion or sum
/// may trust a value that came from outside.
final class ServerState {
    static let version = "0.1.0"

    let database: Database
    /// One line for CrossBar's log. Never a name, key, code, token or address, nor a text for the user.
    let log: @Sendable (String) -> Void
    /// Lowercase.
    let macID: String
    /// What this Mac is called, and when its user chose that, or 0.
    var name: LinkOwnName
    /// The port on 127.0.0.1, while phones or other Macs can connect.
    let port: Int?
    let servesPhones: Bool
    let servesMacs: Bool
    let page: PageFiles
    /// The host of the address that Tailscale publishes, and its port unless that is 443.
    var published: String?
    var accounts: [LinkAccount] = []
    /// When the last `limits` arrived.
    var updatedAt: Int?
    var seats: MacReport.Seats?
    var costs: [String: [LinkCost]] = [:]
    /// The Macs that were connected to this one, by id.
    var others: [String: OtherMac] = [:]
    /// What the app was last told about them.
    var told: LinkMacs?
    /// The revisions of what the app knows about the other Macs.
    var toldShared: [SharedTopic: String] = [:]
    /// The most sessions of each Mac that anyone wanted to see, and what the app knows of that.
    var sessionsWanted = 0
    var toldSessionsWanted = 0
    var codes = PairingCodes()
    var hubMove: HubMove?
    /// Set once another Mac is the hub in place of this one.
    var moved: MovedHub?
    var requests: Requests
    /// What the app has to be told. `LocalServer` empties it after every call.
    var events: [LinkEvent] = []

    init(
        database: Database, macID: String, name: LinkOwnName, port: Int?, servesPhones: Bool = true, servesMacs: Bool = true,
        page: PageFiles = .placeholder, log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.database = database
        self.macID = macID.lowercased()
        self.name = name
        self.port = port
        self.servesPhones = servesPhones
        self.servesMacs = servesMacs
        self.page = page
        self.log = log
        requests = Requests(log: log)
    }

    /// Once, before anything else.
    func greet(forwards: Bool, now: Int) throws {
        events.append(.ready(LinkReady(version: Self.version, port: port, historySince: try database.historySince())))
        try findMoved(forwards: forwards, now: now)
        try sendDevices()
        try knowMacs()
        tellMacs(now: now)
    }

    func sendDevices() throws { events.append(.devices(try database.devices().map(\.shown))) }

    func request(_ id: String, _ kind: LinkRequest.Kind, now: Int) {
        events.append(.request(LinkRequest(id: id, kind: kind, expiresAt: now + Requests.validFor)))
    }

    /// Ends a code that is too old.
    func expireCode(now: Int) {
        if codes.expire(now: now) { events.append(.pairing(.ended(.expired))) }
    }

    /// Ends the code that works now, if there is one.
    func cancelCode() {
        if codes.cancel() { events.append(.pairing(.ended(.cancelled))) }
    }

    func receive(_ message: LinkMessage, now: Int) {
        do { try apply(message, now: now) } catch { logDatabase(error) }
        tellMacs(now: now)
    }

    func logDatabase(_ error: any Error) { log("database error: \((error as? SQLiteError)?.description ?? "unexpected error")") }

    private func apply(_ message: LinkMessage, now: Int) throws {
        requests.settle(now: now)
        switch message {
        case .hello:
            break
        case .limits(let accounts):
            self.accounts = accounts
            updatedAt = now
            try database.record(accounts, mac: macID)
        case .seats(let apps, let busy):
            seats = MacReport.Seats(apps: apps, busy: busy)
        case .costs(let costs):
            self.costs = costs
        case .usage(let usage):
            try database.store(.usage, StoredShared(usage), mac: macID)
        case .sessions(let sessions):
            try database.store(.sessions, StoredShared(sessions), mac: macID)
        case .sessionsWanted(let count):
            sessionsWanted = max(sessionsWanted, count)
        case .publish(let origin):
            published = origin.flatMap(Self.publishedHost)
            log("the phone page is \(published == nil ? "not published" : "published")")
        case .pairStart(let guest):
            let code = codes.start(guest, now: now)
            events.append(.pairing(.code(code.text, for: guest, expiresAt: code.expiresAt)))
        case .pairCancel:
            expireCode(now: now)
            cancelCode()
        case .deviceRole(let id, let canChange):
            try database.setRole(id, canChange: canChange)
            try sendDevices()
        case .deviceRemove(let id):
            try remove(id)
        case .change(let id, let wish):
            changeElsewhere(id, wish, now: now)
        case .rename(let mac, let name, let namedAt):
            // Only a name without any letter is refused, and a database error is in the log of the next change.
            try? rename(mac: mac, name, namedAt: namedAt, now: now)
        case .moveHub(let mac):
            moveHubFromHere(to: mac, now: now)
        case .followed:
            try followed()
        case .takeOver(let id, let name, let origin):
            try beginTakingOver(from: MovedHub(id: id, name: name, origin: origin), now: now)
        case .takePage(let archive):
            try takePage(archive)
        case .stopTakingOver:
            try stopTakingOver()
        case .started(let id):
            requests.started(id, mac: macID, now: now)
        case .result(let id, let result):
            requests.ended(id, result, mac: macID, now: now)
        }
    }

    /// Disconnects a phone or a Mac for good.
    func remove(_ id: String) throws {
        if try database.removeDevice(id) { log("removed device \(id.prefix(8))") }
        try knowMacs()
        try sendDevices()
    }
}
