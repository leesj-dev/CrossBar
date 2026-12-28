import CrossBarSeats
import Foundation

/// Another Mac as it last reported itself.
public struct LinkMac: Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var isOnline: Bool
    /// Nil while it is online.
    public var lastSeenAt: Int?
    public var apps: [SeatState]
    public var busy: LinkBusy?
    /// What that Mac calls the accounts of its apps.
    public var names: [AccountKey: String]

    public init(
        id: String, name: String, isOnline: Bool = true, lastSeenAt: Int? = nil, apps: [SeatState] = [], busy: LinkBusy? = nil,
        names: [AccountKey: String] = [:]
    ) {
        self.id = id
        self.name = name
        self.isOnline = isOnline
        self.lastSeenAt = lastSeenAt
        self.apps = apps
        self.busy = busy
        self.names = names
    }
}

extension LinkMac: Decodable {
    private enum CodingKeys: String, CodingKey {
        case id, name, online, apps, busy, names
        case lastSeenAt = "last_seen_at"
    }

    public init(from decoder: any Decoder) throws {
        let mac = try decoder.container(keyedBy: CodingKeys.self)
        id = try mac.decode(String.self, forKey: .id)
        name = try mac.decode(String.self, forKey: .name)
        isOnline = try mac.decode(Bool.self, forKey: .online)
        lastSeenAt = try mac.decodeIfPresent(Int.self, forKey: .lastSeenAt)
        // An app that only a newer CrossBar knows is left out, and the others still show.
        apps = try mac.decode([Known<SeatState>].self, forKey: .apps).compactMap(\.value)
        busy = try mac.decodeIfPresent(Known<LinkBusy>.self, forKey: .busy)?.value
        let names = try mac.decodeIfPresent([String: String].self, forKey: .names) ?? [:]
        self.names = Dictionary(uniqueKeysWithValues: names.map { (AccountKey(rawValue: $0.key), $0.value) })
    }
}

/// Something of a list that this version may not know.
struct Known<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
}

/// How far a change on another Mac is that this Mac asked for.
public struct LinkChange: Decodable, Equatable, Identifiable, Sendable {
    public enum State: String, Decodable, Sendable {
        case waiting, running, done, failed, expired, unknown
        case needsConfirmation = "needs_confirmation"
    }

    public var id: String
    public var state: State
    public var message: String?
    /// With `needsConfirmation`, in the words of the Mac that would change.
    public var sessions: Int?
    public var title: String?
    public var confirm: String?

    public init(
        id: String, state: State, message: String? = nil, sessions: Int? = nil, title: String? = nil, confirm: String? = nil
    ) {
        self.id = id
        self.state = state
        self.message = message
        self.sessions = sessions
        self.title = title
        self.confirm = confirm
    }

    public var isOpen: Bool { state == .waiting || state == .running }
}

public struct LinkMacs: Decodable, Equatable, Sendable {
    public var macs: [LinkMac]
    public var changes: [LinkChange]
    public var move: LinkHubMove?

    public init(macs: [LinkMac] = [], changes: [LinkChange] = [], move: LinkHubMove? = nil) {
        self.macs = macs
        self.changes = changes
        self.move = move
    }
}

/// The hub on its way to another Mac, or why it didn't get there.
public struct LinkHubMove: Decodable, Equatable, Identifiable, Sendable {
    public var id: String
    public var to: String
    public var problem: String?

    public init(id: String, to: String, problem: String? = nil) {
        self.id = id
        self.to = to
        self.problem = problem
    }
}

/// What this Mac is called, and when its user chose that. 0 stands for the computer's own name.
public struct LinkOwnName: Decodable, Equatable, Sendable {
    public var name: String
    public var namedAt: Int

    public init(name: String, namedAt: Int) {
        self.name = name
        self.namedAt = namedAt
    }

    private enum CodingKeys: String, CodingKey {
        case name
        case namedAt = "named_at"
    }
}

/// A request as it is written on the pipe and in the answers of the main Mac.
struct LinkWaiting: Decodable {
    let id: String
    /// Nil for a kind or an app this version doesn't know.
    let kind: LinkRequest.Kind?

    private enum CodingKeys: String, CodingKey {
        case id, kind, app, account
        case confirmedSessions = "confirmed_sessions"
    }

    init(from decoder: any Decoder) throws {
        let request = try decoder.container(keyedBy: CodingKeys.self)
        id = try request.decode(String.self, forKey: .id)
        switch try request.decode(String.self, forKey: .kind) {
        case "refresh":
            kind = .refresh
        case "change":
            kind = .change(
                try request.decode(SeatApp.self, forKey: .app), to: try request.decode(AccountKey.self, forKey: .account),
                confirmedSessions: try request.decodeIfPresent(Int.self, forKey: .confirmedSessions))
        default:
            kind = nil
        }
    }

    func request(expiresAt: Int) -> LinkRequest? { kind.map { LinkRequest(id: id, kind: $0, expiresAt: expiresAt) } }
}

/// What the main Mac answers to a Mac that asks for news.
struct MainMacNews: Decodable {
    let version: String
    let wantsState: Bool
    let macs: LinkMacs
    let requests: [LinkWaiting]
    /// The revision of what the other Macs used.
    let usage: String
    /// Nil from an earlier version, which knows no names, invitations or moves.
    let own: LinkOwnName?
    let takeOver: Bool

    private enum CodingKeys: String, CodingKey {
        case version, requests, usage, own
        case wantsState = "wants_state"
        case takeOver = "take_over"
    }

    init(from decoder: any Decoder) throws {
        let news = try decoder.container(keyedBy: CodingKeys.self)
        version = try news.decode(String.self, forKey: .version)
        wantsState = try news.decode(Bool.self, forKey: .wantsState)
        usage = try news.decode(String.self, forKey: .usage)
        macs = try LinkMacs(from: decoder)
        own = try news.decodeIfPresent(LinkOwnName.self, forKey: .own)
        takeOver = try news.decodeIfPresent(Bool.self, forKey: .takeOver) ?? false
        requests = try news.decode([Known<LinkWaiting>].self, forKey: .requests).compactMap(\.value)
    }
}

/// What this Mac tells the main Mac about itself. A part that is nil is unchanged.
struct MacReport: Encodable, Equatable {
    struct Seats: Encodable, Equatable {
        var apps: [SeatState]
        var busy: LinkBusy?
    }

    var accounts: [LinkAccount]?
    var seats: Seats?
    var costs: [String: [LinkCost]]?
    /// Whether this is everything there is to tell.
    var isAll = false
    /// Whether this Mac has another name. The name goes with every report.
    var isRenamed = false

    var isEmpty: Bool { accounts == nil && seats == nil && costs == nil && !isAll && !isRenamed }

    /// Puts back what could not be sent, unless there is something newer.
    mutating func putBack(_ earlier: MacReport) {
        accounts = accounts ?? earlier.accounts
        seats = seats ?? earlier.seats
        costs = costs ?? earlier.costs
        isAll = isAll || earlier.isAll
        isRenamed = isRenamed || earlier.isRenamed
    }
}
