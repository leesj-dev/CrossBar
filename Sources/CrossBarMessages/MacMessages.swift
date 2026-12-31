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

extension LinkMac: Codable {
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

    public func encode(to encoder: any Encoder) throws {
        var mac = encoder.container(keyedBy: CodingKeys.self)
        try mac.encode(id, forKey: .id)
        try mac.encode(name, forKey: .name)
        try mac.encode(isOnline, forKey: .online)
        try mac.encodeIfPresent(lastSeenAt, forKey: .lastSeenAt)
        try mac.encode(apps, forKey: .apps)
        try mac.encodeIfPresent(busy, forKey: .busy)
        try mac.encode(Dictionary(uniqueKeysWithValues: names.map { ($0.key.rawValue, $0.value) }), forKey: .names)
    }
}

/// Something of a list that this version may not know.
package struct Known<Value: Decodable>: Decodable {
    package let value: Value?
    package init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
}

/// How far a change on another Mac is that this Mac asked for.
public struct LinkChange: Codable, Equatable, Identifiable, Sendable {
    public enum State: String, Codable, Sendable {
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

public struct LinkMacs: Codable, Equatable, Sendable {
    public var macs: [LinkMac]
    public var changes: [LinkChange]
    public var move: LinkHubMove?
    /// Whether the hub serves the web dashboard. A hub that doesn't say may.
    public var page: Bool?

    public init(macs: [LinkMac] = [], changes: [LinkChange] = [], move: LinkHubMove? = nil, page: Bool? = nil) {
        self.page = page
        self.macs = macs
        self.changes = changes
        self.move = move
    }
}

/// The hub on its way to another Mac, or why it didn't get there.
public struct LinkHubMove: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var to: String
    public var problem: String?

    public init(id: String, to: String, problem: String? = nil) {
        self.id = id
        self.to = to
        self.problem = problem
    }
}

/// Where the main Mac is and what this Mac shows itself with.
public struct MainMac: Codable, Equatable, Sendable {
    /// Such as `https://mac-mini.example.ts.net:8443`.
    public var origin: String
    public var id: String
    public var name: String
    public var token: String

    public init(origin: String, id: String, name: String, token: String) {
        self.origin = origin
        self.id = id
        self.name = name
        self.token = token
    }
}

/// What this Mac is called, and when its user chose that. 0 stands for the computer's own name.
public struct LinkOwnName: Codable, Equatable, Sendable {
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

/// A request as it is written in the line for the app and in the answers of the main Mac.
package struct LinkWaiting: Codable, Equatable {
    package let id: String
    /// Nil for a kind or an app this version doesn't know.
    package let kind: LinkRequest.Kind?

    private enum CodingKeys: String, CodingKey {
        case id, kind, app, account
        case confirmedSessions = "confirmed_sessions"
    }

    package init(from decoder: any Decoder) throws {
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

    package init(id: String, kind: LinkRequest.Kind) {
        self.id = id
        self.kind = kind
    }

    package func encode(to encoder: any Encoder) throws {
        var request = encoder.container(keyedBy: CodingKeys.self)
        try request.encode(id, forKey: .id)
        switch kind {
        case .change(let app, let account, let confirmedSessions):
            try request.encode("change", forKey: .kind)
            try request.encode(app, forKey: .app)
            try request.encode(account, forKey: .account)
            try request.encodeIfPresent(confirmedSessions, forKey: .confirmedSessions)
        case .refresh, nil:
            try request.encode("refresh", forKey: .kind)
        }
    }

    package func request(expiresAt: Int) -> LinkRequest? { kind.map { LinkRequest(id: id, kind: $0, expiresAt: expiresAt) } }
}

private func sessionCount(_ value: Int) -> Int? {
    (0...10_000).contains(value) ? value : nil
}

/// What the main Mac answers to a Mac that asks for news.
package struct MainMacNews: Codable {
    /// A digest of the rest. Empty while the server makes one.
    package var version: String
    package let wantsState: Bool
    package let macs: LinkMacs
    package let requests: [LinkWaiting]
    /// The revision of what the other Macs used.
    package let usage: String
    /// The revision of their sessions. Nil from an earlier version, which knows none.
    package let sessions: String?
    /// How many of this Mac's sessions someone wants to see.
    package let sessionsWanted: Int
    /// Nil from an earlier version, which knows no names, invitations or moves.
    package let own: LinkOwnName?
    package let takeOver: Bool

    private enum CodingKeys: String, CodingKey {
        case version, requests, usage, sessions, own
        case sessionsWanted = "sessions_wanted"
        case wantsState = "wants_state"
        case takeOver = "take_over"
    }

    package init(from decoder: any Decoder) throws {
        let news = try decoder.container(keyedBy: CodingKeys.self)
        version = try news.decode(String.self, forKey: .version)
        wantsState = try news.decode(Bool.self, forKey: .wantsState)
        usage = try news.decode(String.self, forKey: .usage)
        sessions = try news.decodeIfPresent(String.self, forKey: .sessions)
        sessionsWanted = (try? news.decode(Int.self, forKey: .sessionsWanted)).flatMap(sessionCount) ?? 0
        macs = try LinkMacs(from: decoder)
        own = try news.decodeIfPresent(LinkOwnName.self, forKey: .own)
        takeOver = try news.decodeIfPresent(Bool.self, forKey: .takeOver) ?? false
        requests = try news.decode([Known<LinkWaiting>].self, forKey: .requests).compactMap(\.value)
    }

    package init(
        wantsState: Bool, macs: LinkMacs, requests: [LinkWaiting], usage: String, sessions: String? = nil, sessionsWanted: Int = 0,
        own: LinkOwnName, takeOver: Bool
    ) {
        version = ""
        self.wantsState = wantsState
        self.macs = macs
        self.requests = requests
        self.usage = usage
        self.sessions = sessions
        self.sessionsWanted = sessionsWanted
        self.own = own
        self.takeOver = takeOver
    }

    package func encode(to encoder: any Encoder) throws {
        var news = encoder.container(keyedBy: CodingKeys.self)
        try news.encode(version, forKey: .version)
        try news.encode(wantsState, forKey: .wantsState)
        try news.encode(usage, forKey: .usage)
        try news.encodeIfPresent(sessions, forKey: .sessions)
        try news.encode(sessionsWanted, forKey: .sessionsWanted)
        try macs.encode(to: encoder)
        try news.encodeIfPresent(own, forKey: .own)
        try news.encode(takeOver, forKey: .takeOver)
        try news.encode(requests, forKey: .requests)
    }
}

/// What a Mac tells the main Mac about itself. A part that is nil is unchanged.
package struct MacReport: Equatable, Sendable {
    package struct Seats: Codable, Equatable, Sendable {
        package var apps: [SeatState]
        package var busy: LinkBusy?

        package init(apps: [SeatState], busy: LinkBusy? = nil) {
            self.apps = apps
            self.busy = busy
        }

        package init(from decoder: any Decoder) throws {
            let seats = try decoder.container(keyedBy: CodingKeys.self)
            // An app that only a newer CrossBar knows is left out.
            apps = try seats.decode([Known<SeatState>].self, forKey: .apps).compactMap(\.value)
            busy = try seats.decodeIfPresent(Known<LinkBusy>.self, forKey: .busy)?.value
        }

        private enum CodingKeys: String, CodingKey { case apps, busy }
    }

    package var accounts: [LinkAccount]?
    package var seats: Seats?
    package var costs: [String: [LinkCost]]?
    /// How many of each other Mac's sessions this Mac's user wants to see.
    package var sessionsWanted: Int?
    /// Whether this is everything there is to tell.
    package var isAll = false
    /// Whether this Mac has another name. The name goes with every report.
    package var isRenamed = false

    package init() {}

    package var isEmpty: Bool { accounts == nil && seats == nil && costs == nil && sessionsWanted == nil && !isAll && !isRenamed }

    /// Puts back what could not be sent, unless there is something newer.
    package mutating func putBack(_ earlier: MacReport) {
        accounts = accounts ?? earlier.accounts
        seats = seats ?? earlier.seats
        costs = costs ?? earlier.costs
        sessionsWanted = sessionsWanted ?? earlier.sessionsWanted
        isAll = isAll || earlier.isAll
        isRenamed = isRenamed || earlier.isRenamed
    }
}

/// A report as it travels, with who sends it and what its clock shows.
package struct MacReportMessage: Codable {
    package var `protocol` = LinkProtocol.version
    package var now: Int
    package var name: LinkOwnName
    /// Whether this CrossBar can follow the hub to another Mac.
    package var canMove: Bool
    package var report: MacReport

    package init(now: Int, name: LinkOwnName, canMove: Bool = true, report: MacReport) {
        self.now = now
        self.name = name
        self.canMove = canMove
        self.report = report
    }

    private enum CodingKeys: String, CodingKey {
        case `protocol`, now, name, accounts, seats, costs
        case sessionsWanted = "sessions_wanted"
        case namedAt = "named_at"
        case canMove = "can_move"
        case isAll = "is_all"
    }

    package init(from decoder: any Decoder) throws {
        let body = try decoder.container(keyedBy: CodingKeys.self)
        `protocol` = try body.decode(Int.self, forKey: .protocol)
        now = try body.decode(Int.self, forKey: .now)
        name = LinkOwnName(
            name: try body.decode(String.self, forKey: .name), namedAt: try body.decodeIfPresent(Int.self, forKey: .namedAt) ?? 0)
        canMove = try body.decodeIfPresent(Bool.self, forKey: .canMove) ?? false
        report = MacReport()
        report.isAll = try body.decodeIfPresent(Bool.self, forKey: .isAll) ?? false
        report.accounts = try body.decodeIfPresent([LinkAccount].self, forKey: .accounts)
        report.seats = try body.decodeIfPresent(MacReport.Seats.self, forKey: .seats)
        report.costs = try body.decodeIfPresent([String: [LinkCost]].self, forKey: .costs)
        report.sessionsWanted = (try? body.decode(Int.self, forKey: .sessionsWanted)).flatMap(sessionCount)
    }

    package func encode(to encoder: any Encoder) throws {
        var body = encoder.container(keyedBy: CodingKeys.self)
        try body.encode(`protocol`, forKey: .protocol)
        try body.encode(now, forKey: .now)
        try body.encode(name.name, forKey: .name)
        try body.encode(name.namedAt, forKey: .namedAt)
        try body.encode(canMove, forKey: .canMove)
        try body.encode(report.isAll, forKey: .isAll)
        try body.encodeIfPresent(report.accounts, forKey: .accounts)
        try body.encodeIfPresent(report.seats, forKey: .seats)
        try body.encodeIfPresent(report.costs, forKey: .costs)
        try body.encodeIfPresent(report.sessionsWanted, forKey: .sessionsWanted)
    }
}
