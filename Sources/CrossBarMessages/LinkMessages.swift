import Foundation

/// What the app and its server say to each other. Between the app and the development program `crossbar-server` it is
/// one JSON object per line, named by `type`. Times are whole
/// epoch seconds. The field names are spelled out, because the resources and the apps keep the names they have
/// elsewhere.
public enum LinkProtocol {
    public static let version = 1
}

// MARK: - App to server

/// A limit or a balance as `crossbar.limits.v2` prints it.
public struct LimitResource: Codable, Equatable, Sendable {
    public var kind: String
    public var unit: String
    public var used: Double?
    public var available: Double?
    public var limit: Double?
    public var remaining: Double?
    public var utilization: Double?
    public var resetsAt: String?
    public var windowSeconds: Double?
    public var expiresAt: [String]?

    public init(kind: String, unit: String) {
        self.kind = kind
        self.unit = unit
    }
}

public struct LinkAccount: Codable, Equatable, Sendable {
    public var key: AccountKey
    public var provider: String
    public var providerName: String
    public var name: String
    public var plan: String?
    public var problem: String?
    /// Nil, like `expiresAt`, for an account that was never read.
    public var fetchedAt: Int?
    public var expiresAt: Int?
    public var resources: [String: LimitResource]

    public init(
        key: AccountKey, provider: String, providerName: String, name: String, plan: String? = nil, problem: String? = nil,
        fetchedAt: Int? = nil, expiresAt: Int? = nil, resources: [String: LimitResource] = [:]
    ) {
        self.key = key
        self.provider = provider
        self.providerName = providerName
        self.name = name
        self.plan = plan
        self.problem = problem
        self.fetchedAt = fetchedAt
        self.expiresAt = expiresAt
        self.resources = resources
    }

    private enum CodingKeys: String, CodingKey {
        case key, provider, name, plan, problem, resources
        case providerName = "provider_name"
        case fetchedAt = "fetched_at"
        case expiresAt = "expires_at"
    }

    public init(from decoder: any Decoder) throws {
        let account = try decoder.container(keyedBy: CodingKeys.self)
        key = try account.decode(AccountKey.self, forKey: .key)
        provider = try account.decode(String.self, forKey: .provider)
        providerName = try account.decode(String.self, forKey: .providerName)
        name = try account.decode(String.self, forKey: .name)
        plan = try account.decodeIfPresent(String.self, forKey: .plan)
        problem = try account.decodeIfPresent(String.self, forKey: .problem)
        fetchedAt = try account.decodeIfPresent(Int.self, forKey: .fetchedAt)
        expiresAt = try account.decodeIfPresent(Int.self, forKey: .expiresAt)
        // A resource that only a newer CrossBar can read is left out, and the others still count.
        resources = try account.decodeIfPresent([String: Known<LimitResource>].self, forKey: .resources)?.compactMapValues(\.value) ?? [:]
    }
}

/// US dollars spent in the 10 minutes from `start`.
public struct LinkCost: Codable, Equatable, Sendable {
    public var start: Int
    public var dollars: Double

    public init(start: Int, dollars: Double) {
        self.start = start
        self.dollars = dollars
    }

    public init(from decoder: any Decoder) throws {
        var pair = try decoder.unkeyedContainer()
        start = try pair.decode(Int.self)
        dollars = try pair.decode(Double.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var pair = encoder.unkeyedContainer()
        try pair.encode(start)
        try pair.encode(dollars)
    }
}

public struct LinkHello: Equatable, Sendable {
    public var appVersion: String
    public var macID: String
    public var macName: String
    /// Whether phones can connect, and whether other Macs can. Without either the server only records.
    public var phone: Bool
    public var macs: Bool
    /// When the user chose the name, or 0.
    public var namedAt: Int
    /// Whether Macs only come here to learn where the hub went.
    public var forwards: Bool

    public init(
        appVersion: String, macID: UUID, macName: String, phone: Bool, macs: Bool = false, namedAt: Int = 0, forwards: Bool = false
    ) {
        self.appVersion = appVersion
        self.macID = macID.uuidString.lowercased()
        self.macName = macName
        self.phone = phone
        self.macs = macs
        self.namedAt = namedAt
        self.forwards = forwards
    }
}

/// What a new code connects.
public enum LinkGuest: Equatable, Sendable {
    case phone(canChange: Bool)
    case mac
}

/// A change of an app's account on another Mac.
public struct LinkWish: Equatable, Sendable {
    public var mac: String
    public var app: SeatApp
    public var account: AccountKey
    /// The sessions the user agreed to end. Nil when nothing was confirmed yet.
    public var confirmedSessions: Int?

    public init(mac: String, app: SeatApp, account: AccountKey, confirmedSessions: Int? = nil) {
        self.mac = mac
        self.app = app
        self.account = account
        self.confirmedSessions = confirmedSessions
    }
}

extension LinkWish: Codable {
    private enum CodingKeys: String, CodingKey {
        case mac, app
        case account = "account_id"
        case confirmedSessions = "confirmed_sessions"
    }
}

public enum LinkResult: Equatable, Sendable {
    case done
    case failed(String)
    case needsConfirmation(sessions: Int, title: String, message: String, confirm: String)
}

extension LinkResult: Codable {
    private enum CodingKeys: String, CodingKey { case status, message, sessions, title, confirm }

    public init(from decoder: any Decoder) throws {
        let result = try decoder.container(keyedBy: CodingKeys.self)
        let message = try result.decodeIfPresent(String.self, forKey: .message)
        switch try result.decode(String.self, forKey: .status) {
        case "done":
            self = .done
        case "failed":
            self = .failed(message ?? "Something went wrong.")
        case "needs_confirmation":
            self = .needsConfirmation(
                sessions: try result.decodeIfPresent(Int.self, forKey: .sessions) ?? 0,
                title: try result.decodeIfPresent(String.self, forKey: .title) ?? "", message: message ?? "",
                confirm: try result.decodeIfPresent(String.self, forKey: .confirm) ?? "")
        default:
            throw DecodingError.dataCorruptedError(forKey: .status, in: result, debugDescription: "an unknown status")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var result = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .done:
            try result.encode("done", forKey: .status)
        case .failed(let message):
            try result.encode("failed", forKey: .status)
            try result.encode(message, forKey: .message)
        case .needsConfirmation(let sessions, let title, let message, let confirm):
            try result.encode("needs_confirmation", forKey: .status)
            try result.encode(sessions, forKey: .sessions)
            try result.encode(title, forKey: .title)
            try result.encode(message, forKey: .message)
            try result.encode(confirm, forKey: .confirm)
        }
    }
}

public enum LinkMessage: Equatable, Sendable {
    case hello(LinkHello)
    case limits([LinkAccount])
    case seats([SeatState], busy: LinkBusy?)
    /// By provider. `antigravityOther` is what Antigravity's models that aren't Gemini cost.
    case costs([String: [LinkCost]])
    case usage(LinkUsage)
    case sessions(LinkSessions)
    /// How many of each other Mac's sessions to tell here.
    case sessionsWanted(Int)
    case publish(origin: String?)
    case pairStart(LinkGuest)
    case pairCancel
    case deviceRole(id: String, canChange: Bool)
    case deviceRemove(id: String)
    case started(id: String)
    case result(id: String, LinkResult)
    case change(id: String, LinkWish)
    /// A name for a Mac. `namedAt` goes with this one's own.
    case rename(mac: String, String, namedAt: Int?)
    /// Makes another Mac the hub.
    case moveHub(to: String)
    /// This Mac is connected to the new hub.
    case followed
    /// This Mac becomes the hub in place of `hub`, and gets its history page by page.
    case takeOver(id: String, name: String, origin: String)
    case takePage(Data)
    case stopTakingOver
}

public struct LinkBusy: Codable, Equatable, Sendable {
    public var app: SeatApp
    public var account: AccountKey

    public init(app: SeatApp, account: AccountKey) {
        self.app = app
        self.account = account
    }
}

extension LinkMessage: Encodable {
    private enum LineKeys: String, CodingKey {
        case type, mac, accounts, apps, busy, costs, origin, id, name, hub, count
        case canChange = "can_change"
        case namedAt = "named_at"
    }

    public func encode(to encoder: any Encoder) throws {
        var line = encoder.container(keyedBy: LineKeys.self)
        switch self {
        case .hello(let hello):
            try line.encode("hello", forKey: .type)
            try hello.encode(to: encoder)
        case .limits(let accounts):
            try line.encode("limits", forKey: .type)
            try line.encode(accounts, forKey: .accounts)
        case .seats(let apps, let busy):
            try line.encode("seats", forKey: .type)
            try line.encodeIfPresent(busy, forKey: .busy)
            try line.encode(apps, forKey: .apps)
        case .costs(let costs):
            try line.encode("costs", forKey: .type)
            try line.encode(costs, forKey: .costs)
        case .usage(let usage):
            try line.encode("usage", forKey: .type)
            try usage.encode(to: encoder)
        case .sessions(let sessions):
            try line.encode("sessions", forKey: .type)
            try sessions.encode(to: encoder)
        case .sessionsWanted(let count):
            try line.encode("sessions_wanted", forKey: .type)
            try line.encode(count, forKey: .count)
        case .publish(let origin):
            try line.encode("publish", forKey: .type)
            // The only field that is null rather than missing.
            try line.encode(origin, forKey: .origin)
        case .pairStart(let guest):
            try line.encode("pair_start", forKey: .type)
            switch guest {
            case .phone(let canChange): try line.encode(canChange, forKey: .canChange)
            case .mac: try line.encode(true, forKey: .mac)
            }
        case .pairCancel:
            try line.encode("pair_cancel", forKey: .type)
        case .deviceRole(let id, let canChange):
            try line.encode("device_role", forKey: .type)
            try line.encode(id, forKey: .id)
            try line.encode(canChange, forKey: .canChange)
        case .deviceRemove(let id):
            try line.encode("device_remove", forKey: .type)
            try line.encode(id, forKey: .id)
        case .started(let id):
            try line.encode("started", forKey: .type)
            try line.encode(id, forKey: .id)
        case .result(let id, let result):
            try line.encode("result", forKey: .type)
            try line.encode(id, forKey: .id)
            try result.encode(to: encoder)
        case .change(let id, let wish):
            try line.encode("change", forKey: .type)
            try line.encode(id, forKey: .id)
            try wish.encode(to: encoder)
        case .rename(let mac, let name, let namedAt):
            try line.encode("rename", forKey: .type)
            try line.encode(mac, forKey: .mac)
            try line.encode(name, forKey: .name)
            try line.encodeIfPresent(namedAt, forKey: .namedAt)
        case .moveHub(let mac):
            try line.encode("move_hub", forKey: .type)
            try line.encode(mac, forKey: .mac)
        case .followed:
            try line.encode("followed", forKey: .type)
        case .takeOver(let id, let name, let origin):
            struct Hub: Encodable { var id, name, origin: String }
            try line.encode("take_over", forKey: .type)
            try line.encode(Hub(id: id, name: name, origin: origin), forKey: .hub)
        case .takePage:
            try line.encode("take_page", forKey: .type)
        case .stopTakingOver:
            try line.encode("stop_taking_over", forKey: .type)
        }
    }

    /// The message with its line end.
    package func line() throws -> Data {
        if case .takePage(let page) = self {
            // Passed on as it came. JSON has line ends only between its parts.
            return Data(#"{"type":"take_page","archive":"#.utf8) + page.map { $0 == 0x0A || $0 == 0x0D ? 0x20 : $0 } + Data("}\n".utf8)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return try encoder.encode(self) + [0x0A]
    }
}

// MARK: - Server to app

public struct LinkReady: Codable, Equatable, Sendable {
    public var version: String
    /// Where the server listens on this Mac. Nil when nobody can connect.
    public var port: Int?
    /// The time of the oldest reading.
    public var historySince: Int?

    public init(version: String, port: Int? = nil, historySince: Int? = nil) {
        self.version = version
        self.port = port
        self.historySince = historySince
    }

    private enum CodingKeys: String, CodingKey {
        case version, port
        case historySince = "history_since"
    }
}

/// A phone or a Mac that was connected to this Mac.
public struct LinkDevice: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var canChange: Bool
    /// The id of a Mac. Nil for a phone.
    public var mac: String?
    public var createdAt: Int
    public var lastSeenAt: Int

    public init(id: String, name: String, canChange: Bool, mac: String? = nil, createdAt: Int, lastSeenAt: Int) {
        self.id = id
        self.name = name
        self.canChange = canChange
        self.mac = mac
        self.createdAt = createdAt
        self.lastSeenAt = lastSeenAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, mac
        case canChange = "can_change"
        case createdAt = "created_at"
        case lastSeenAt = "last_seen_at"
    }
}

public enum LinkPairing: Equatable, Sendable {
    public enum End: String, Codable, Sendable { case used, expired, locked, cancelled }

    case code(String, for: LinkGuest, expiresAt: Int)
    case ended(End)
}

/// Something a phone or another Mac asked for.
public struct LinkRequest: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case refresh
        /// `confirmedSessions` is nil when nothing was confirmed yet.
        case change(SeatApp, to: AccountKey, confirmedSessions: Int?)
    }

    public var id: String
    public var kind: Kind
    /// Nothing may be started at this time or later, by this Mac's clock.
    public var expiresAt: Int

    public init(id: String, kind: Kind, expiresAt: Int) {
        self.id = id
        self.kind = kind
        self.expiresAt = expiresAt
    }
}

public enum LinkEvent: Equatable, Sendable {
    case ready(LinkReady)
    case devices([LinkDevice])
    case pairing(LinkPairing)
    case request(LinkRequest)
    case macs(LinkMacs)
    case usage(LinkUsageNews)
    case sessions(LinkDaysNews<LinkSession>)
    /// How many of this Mac's sessions another one wants.
    case sessionsWanted(Int)
    /// Another Mac gave this one a name.
    case renamed(LinkOwnName)
    /// Another Mac is the hub now, and this is how to connect to it.
    case moved(MainMac)
    case takingOver(LinkTakingOver)
}

/// How far the server is with taking over.
public enum LinkTakingOver: Equatable, Sendable {
    /// The hub so far connects with this token.
    case begun(token: String)
    case tookPage
}

extension LinkEvent {
    private enum CodingKeys: String, CodingKey {
        case type, `protocol`, devices, code, ended, mac, step, token, count
        case canChange = "can_change"
        case expiresAt = "expires_at"
    }

    /// `event` is nil for a type or a request this version doesn't know.
    private struct Line: Decodable {
        var event: LinkEvent?

        init(from decoder: any Decoder) throws {
            let line = try decoder.container(keyedBy: CodingKeys.self)
            switch try line.decode(String.self, forKey: .type) {
            case "ready":
                guard try line.decode(Int.self, forKey: .protocol) == LinkProtocol.version else {
                    throw DecodingError.dataCorruptedError(forKey: .protocol, in: line, debugDescription: "another protocol")
                }
                event = .ready(try LinkReady(from: decoder))
            case "devices":
                event = .devices(try line.decode([LinkDevice].self, forKey: .devices))
            case "pairing":
                if let end = try line.decodeIfPresent(LinkPairing.End.self, forKey: .ended) {
                    event = .pairing(.ended(end))
                } else {
                    let isForMac = try line.decodeIfPresent(Bool.self, forKey: .mac) ?? false
                    event = .pairing(.code(
                        try line.decode(String.self, forKey: .code),
                        for: isForMac ? .mac : .phone(canChange: try line.decode(Bool.self, forKey: .canChange)),
                        expiresAt: try line.decode(Int.self, forKey: .expiresAt)))
                }
            case "request":
                let expiresAt = try line.decode(Int.self, forKey: .expiresAt)
                event = try LinkWaiting(from: decoder).request(expiresAt: expiresAt).map { .request($0) }
            case "macs":
                event = .macs(try LinkMacs(from: decoder))
            case "usage":
                event = .usage(try LinkUsageNews(from: decoder))
            case "sessions":
                event = .sessions(try LinkDaysNews(from: decoder))
            case "sessions_wanted":
                event = .sessionsWanted(try line.decode(Int.self, forKey: .count))
            case "renamed":
                event = .renamed(try LinkOwnName(from: decoder))
            case "moved":
                event = .moved(try MainMac(from: decoder))
            case "hub":
                switch try line.decode(String.self, forKey: .step) {
                case "begun": event = .takingOver(.begun(token: try line.decode(String.self, forKey: .token)))
                case "taken": event = .takingOver(.tookPage)
                default: break
                }
            default:
                break
            }
        }
    }

    /// Nil for a message this version doesn't know.
    package static func parse(_ line: Data) throws -> LinkEvent? { try JSONDecoder().decode(Line.self, from: line).event }
}
