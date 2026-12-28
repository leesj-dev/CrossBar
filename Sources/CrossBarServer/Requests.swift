import CrossBarMessages
import Foundation

/// A little longer than a request is valid, so that "expired" is never said about one that still starts.
private let startWithin = Requests.validFor + 2
private let refreshWithin = 150
private let refreshAgainAfter = 30
private let changeWithin = 180
private let keepFor = 600

/// A change as whoever asked for it sees it. It encodes for the phone: id, mac, app, account_id, state, and sessions, title,
/// message and confirm unless they are nil.
struct Change: Encodable, Equatable {
    var id: String
    var wish: LinkWish
    var state: LinkChange.State
    /// The Mac that asked, or nil for a phone.
    var by: String?
    fileprivate var sessions: Int?
    fileprivate var title: String?
    fileprivate var message: String?
    fileprivate var confirm: String?
    /// When it was sent, started or ended, whichever came last.
    fileprivate var since = 0

    init(id: String, wish: LinkWish, state: LinkChange.State, by: String? = nil) {
        self.id = id
        self.wish = wish
        self.state = state
        self.by = by
    }

    /// For a Mac's app.
    var shown: LinkChange {
        LinkChange(id: id, state: state, message: message, sessions: sessions, title: title, confirm: confirm)
    }

    private enum CodingKeys: String, CodingKey {
        case id, mac, app, state, sessions, title, message, confirm
        case account = "account_id"
    }

    func encode(to encoder: any Encoder) throws {
        var change = encoder.container(keyedBy: CodingKeys.self)
        try change.encode(id, forKey: .id)
        try change.encode(wish.mac, forKey: .mac)
        try change.encode(wish.app, forKey: .app)
        try change.encode(wish.account, forKey: .account)
        try change.encode(state, forKey: .state)
        try change.encodeIfPresent(sessions, forKey: .sessions)
        try change.encodeIfPresent(title, forKey: .title)
        try change.encodeIfPresent(message, forKey: .message)
        try change.encodeIfPresent(confirm, forKey: .confirm)
    }
}

/// The last request to read the limits again.
struct Refresh {
    fileprivate enum Reading { case waiting, started, ended }

    let id: String
    private let sentAt: Int
    /// How far each Mac is that was asked.
    private var macs: [String: Reading]

    init(id: String, macs: [String], now: Int) {
        self.id = id
        sentAt = now
        self.macs = Dictionary(macs.map { ($0, Reading.waiting) }, uniquingKeysWith: { first, _ in first })
    }

    func isRunning(now: Int) -> Bool {
        macs.values.contains { reading in
            switch reading {
            case .waiting: now < sentAt + startWithin
            case .started: now < sentAt + refreshWithin
            case .ended: false
            }
        }
    }

    func isRecent(now: Int) -> Bool { now < sentAt + refreshAgainAfter }

    fileprivate func waits(for mac: String, now: Int) -> Bool { macs[mac] == .waiting && now < sentAt + startWithin }

    /// Nothing for a Mac that wasn't asked.
    fileprivate mutating func enter(_ mac: String, _ reading: Reading) {
        if macs[mac] != nil { macs[mac] = reading }
    }
}

/// What phones and Macs ask CrossBar to do.
struct Requests {
    /// CrossBar runs nothing at or after this many seconds.
    static let validFor = 30

    var refresh: Refresh?
    private var changes: [String: Change] = [:]
    private let log: @Sendable (String) -> Void

    init(log: @escaping @Sendable (String) -> Void) { self.log = log }

    /// Ends what took too long and forgets what ended long ago. Call it before anything else.
    mutating func settle(now: Int) {
        for (id, change) in changes {
            switch change.state {
            case .waiting where now >= change.since + startWithin:
                enter(id, .expired, since: change.since + startWithin)
            case .running where now >= change.since + changeWithin:
                enter(id, .unknown, since: change.since + changeWithin)
            default:
                break
            }
        }
        changes = changes.filter { $0.value.shown.isOpen || now < $0.value.since + keepFor }
    }

    func change(_ id: String) -> Change? { changes[id] }

    func isChanging(mac: String, app: SeatApp) -> Bool {
        changes.values.contains { $0.wish.mac == mac && $0.wish.app == app && $0.shown.isOpen }
    }

    /// In a stable order.
    func asked(by mac: String) -> [Change] {
        changes.values.filter { $0.by == mac }.sorted { $0.id < $1.id }
    }

    /// What waits for a Mac to start it. Call `settle` first.
    func waiting(for mac: String, now: Int) -> [LinkWaiting] {
        var waiting: [LinkWaiting] = []
        if let refresh, refresh.waits(for: mac, now: now) { waiting.append(LinkWaiting(id: refresh.id, kind: .refresh)) }
        for change in changes.values where change.wish.mac == mac && change.state == .waiting {
            let wish = change.wish
            waiting.append(LinkWaiting(id: change.id, kind: .change(wish.app, to: wish.account, confirmedSessions: wish.confirmedSessions)))
        }
        return waiting.sorted { $0.id < $1.id }
    }

    /// Lets another Mac start what waits for it. That works once, and not after the time for it. Call `settle` first.
    mutating func approve(_ id: String, mac: String, now: Int) -> Bool {
        if refresh?.id == id {
            let waits = refresh?.waits(for: mac, now: now) == true
            if waits { refresh?.enter(mac, .started) }
            return waits
        }
        guard let change = changes[id], change.wish.mac == mac, change.state == .waiting else { return false }
        enter(id, .running, since: now)
        return true
    }

    /// Notes a change that can't even be sent.
    mutating func refuse(_ id: String, _ wish: LinkWish, by: String?, reason: String, now: Int) {
        _ = add(id, wish, by: by, now: now)
        enter(id, .failed, since: now)
        changes[id]?.message = reason
    }

    mutating func add(_ id: String, _ wish: LinkWish, by: String?, now: Int) -> Change {
        var change = Change(id: id, wish: wish, state: .waiting, by: by)
        change.since = now
        changes[id] = change
        return change
    }

    /// This Mac's app shares the server's clock, so it decides itself whether it is too late.
    mutating func started(_ id: String, mac: String, now: Int) {
        if refresh?.id == id {
            refresh?.enter(mac, .started)
        } else if let change = changes[id], change.wish.mac == mac, change.state == .waiting || change.state == .expired {
            enter(id, .running, since: now)
        }
    }

    /// A late result still wins over "expired" and "unknown".
    mutating func ended(_ id: String, _ result: LinkResult, mac: String, now: Int) {
        if refresh?.id == id {
            refresh?.enter(mac, .ended)
            let status = switch result {
            case .done: "Done"
            case .failed: "Failed"
            case .needsConfirmation: "NeedsConfirmation"
            }
            log("refresh ended: \(status)")
            return
        }
        guard let change = changes[id], change.wish.mac == mac else { return }
        guard change.shown.isOpen || change.state == .expired || change.state == .unknown else { return }
        switch result {
        case .done:
            enter(id, .done, since: now)
        case .failed(let message):
            enter(id, .failed, since: now)
            changes[id]?.message = message
        case .needsConfirmation(let sessions, let title, let message, let confirm):
            enter(id, .needsConfirmation, since: now)
            changes[id]?.sessions = sessions
            changes[id]?.title = title
            changes[id]?.message = message
            changes[id]?.confirm = confirm
        }
    }

    private mutating func enter(_ id: String, _ state: LinkChange.State, since: Int) {
        guard var change = changes[id] else { return }
        let name = switch state {
        case .waiting: "Waiting"
        case .running: "Running"
        case .done: "Done"
        case .needsConfirmation: "NeedsConfirmation"
        case .failed: "Failed"
        case .expired: "Expired"
        case .unknown: "Unknown"
        }
        log("change \(id.prefix(8)): \(name)")
        change.state = state
        change.since = since
        change.message = switch state {
        case .expired: "CrossBar didn't answer, so nothing was changed."
        case .unknown: "CrossBar didn't say how this ended. Check which account is in use."
        default: nil
        }
        changes[id] = change
    }
}
