import CrossBarSeats
import Foundation

/// What the app and `crossbar-server` say to each other: one JSON object per line, named by `type`. Times are whole
/// epoch seconds. The field names are spelled out, because the resources and the apps keep the names they have
/// elsewhere.
public enum LinkProtocol {
    public static let version = 1
    /// Without the line's end. A longer line is left out by whoever reads it.
    static let longestLineToServer = 4 << 20
    static let longestLineToApp = 1 << 20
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
}

/// US dollars spent in the 10 minutes from `start`.
public struct LinkCost: Encodable, Equatable, Sendable {
    public var start: Int
    public var dollars: Double

    public init(start: Int, dollars: Double) {
        self.start = start
        self.dollars = dollars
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
    /// Whether phones can connect. Without it the server only records.
    public var phone: Bool

    public init(appVersion: String, macID: UUID, macName: String, phone: Bool) {
        self.appVersion = appVersion
        self.macID = macID.uuidString.lowercased()
        self.macName = macName
        self.phone = phone
    }
}

public enum LinkResult: Equatable, Sendable {
    case done
    case failed(String)
    case needsConfirmation(sessions: Int, title: String, message: String, confirm: String)
}

public enum LinkMessage: Equatable, Sendable {
    case hello(LinkHello)
    case limits([LinkAccount])
    case seats([SeatState], busy: LinkBusy?)
    case costs([String: [LinkCost]])
    case publish(origin: String?)
    case pairStart(canChange: Bool)
    case pairCancel
    case deviceRole(id: String, canChange: Bool)
    case deviceRemove(id: String)
    case started(id: String)
    case result(id: String, LinkResult)
}

public struct LinkBusy: Encodable, Equatable, Sendable {
    public var app: SeatApp
    public var account: AccountKey

    public init(app: SeatApp, account: AccountKey) {
        self.app = app
        self.account = account
    }
}

extension LinkMessage: Encodable {
    private enum CodingKeys: String, CodingKey {
        case type, `protocol`, mac, phone, accounts, apps, busy, costs, origin, id, status, message, sessions, title, confirm
        case appVersion = "app_version"
        case canChange = "can_change"
    }

    private struct Mac: Encodable {
        var id: String
        var name: String
    }

    public func encode(to encoder: any Encoder) throws {
        var line = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .hello(let hello):
            try line.encode("hello", forKey: .type)
            try line.encode(LinkProtocol.version, forKey: .protocol)
            try line.encode(hello.appVersion, forKey: .appVersion)
            try line.encode(Mac(id: hello.macID, name: hello.macName), forKey: .mac)
            try line.encode(hello.phone, forKey: .phone)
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
        case .publish(let origin):
            try line.encode("publish", forKey: .type)
            // The only field that is null rather than missing.
            try line.encode(origin, forKey: .origin)
        case .pairStart(let canChange):
            try line.encode("pair_start", forKey: .type)
            try line.encode(canChange, forKey: .canChange)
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
            switch result {
            case .done:
                try line.encode("done", forKey: .status)
            case .failed(let message):
                try line.encode("failed", forKey: .status)
                try line.encode(message, forKey: .message)
            case .needsConfirmation(let sessions, let title, let message, let confirm):
                try line.encode("needs_confirmation", forKey: .status)
                try line.encode(sessions, forKey: .sessions)
                try line.encode(title, forKey: .title)
                try line.encode(message, forKey: .message)
                try line.encode(confirm, forKey: .confirm)
            }
        }
    }

    /// The message with its line end.
    func line() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return try encoder.encode(self) + [0x0A]
    }
}

// MARK: - Server to app

public struct LinkReady: Decodable, Equatable, Sendable {
    public var version: String
    /// Where the server listens on this Mac. Nil without the phone page.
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

/// A phone that was paired with this Mac.
public struct LinkDevice: Decodable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var canChange: Bool
    public var createdAt: Int
    public var lastSeenAt: Int

    public init(id: String, name: String, canChange: Bool, createdAt: Int, lastSeenAt: Int) {
        self.id = id
        self.name = name
        self.canChange = canChange
        self.createdAt = createdAt
        self.lastSeenAt = lastSeenAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name
        case canChange = "can_change"
        case createdAt = "created_at"
        case lastSeenAt = "last_seen_at"
    }
}

public enum LinkPairing: Equatable, Sendable {
    public enum End: String, Decodable, Sendable { case used, expired, locked, cancelled }

    case code(String, canChange: Bool, expiresAt: Int)
    case ended(End)
}

/// Something a phone asked for.
public struct LinkRequest: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case refresh
        /// `confirmedSessions` is nil when nothing was confirmed yet.
        case change(SeatApp, to: AccountKey, confirmedSessions: Int?)
    }

    public var id: String
    public var kind: Kind
    /// Nothing may be started at this time or later.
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
}

extension LinkEvent {
    private enum CodingKeys: String, CodingKey {
        case type, `protocol`, devices, code, ended, id, kind, app, account
        case canChange = "can_change"
        case expiresAt = "expires_at"
        case confirmedSessions = "confirmed_sessions"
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
                    event = .pairing(.code(
                        try line.decode(String.self, forKey: .code), canChange: try line.decode(Bool.self, forKey: .canChange),
                        expiresAt: try line.decode(Int.self, forKey: .expiresAt)))
                }
            case "request":
                let kind: LinkRequest.Kind
                switch try line.decode(String.self, forKey: .kind) {
                case "refresh":
                    kind = .refresh
                case "change":
                    kind = .change(
                        try line.decode(SeatApp.self, forKey: .app), to: try line.decode(AccountKey.self, forKey: .account),
                        confirmedSessions: try line.decodeIfPresent(Int.self, forKey: .confirmedSessions))
                default:
                    return
                }
                event = .request(LinkRequest(
                    id: try line.decode(String.self, forKey: .id), kind: kind,
                    expiresAt: try line.decode(Int.self, forKey: .expiresAt)))
            default:
                break
            }
        }
    }

    /// Nil for a message this version doesn't know.
    static func parse(_ line: Data) throws -> LinkEvent? { try JSONDecoder().decode(Line.self, from: line).event }
}
