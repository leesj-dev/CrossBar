import CrossBarMessages
import Foundation

// The messages as lines of JSON, for `crossbar-server`, the program that serves invented data while somebody works on
// the page, and for tests. The app and its server hand each other the values themselves.

extension LinkHello: Codable {
    private struct Mac: Codable {
        var id: String
        var name: String
    }

    private enum CodingKeys: String, CodingKey {
        case `protocol`, mac, macs, phone, forwards
        case appVersion = "app_version"
        case namedAt = "named_at"
    }

    public init(from decoder: any Decoder) throws {
        let hello = try decoder.container(keyedBy: CodingKeys.self)
        guard try hello.decode(Int.self, forKey: .protocol) == LinkProtocol.version else {
            throw DecodingError.dataCorruptedError(forKey: .protocol, in: hello, debugDescription: "another protocol")
        }
        let mac = try hello.decode(Mac.self, forKey: .mac)
        guard let id = UUID(uuidString: mac.id) else {
            throw DecodingError.dataCorruptedError(forKey: .mac, in: hello, debugDescription: "not a UUID")
        }
        self.init(
            appVersion: try hello.decode(String.self, forKey: .appVersion), macID: id, macName: mac.name,
            phone: try hello.decode(Bool.self, forKey: .phone), macs: try hello.decodeIfPresent(Bool.self, forKey: .macs) ?? false,
            namedAt: try hello.decodeIfPresent(Int.self, forKey: .namedAt) ?? 0,
            forwards: try hello.decodeIfPresent(Bool.self, forKey: .forwards) ?? false)
    }

    public func encode(to encoder: any Encoder) throws {
        var hello = encoder.container(keyedBy: CodingKeys.self)
        try hello.encode(LinkProtocol.version, forKey: .protocol)
        try hello.encode(appVersion, forKey: .appVersion)
        try hello.encode(Mac(id: macID, name: macName), forKey: .mac)
        try hello.encode(phone, forKey: .phone)
        try hello.encode(macs, forKey: .macs)
        if namedAt > 0 { try hello.encode(namedAt, forKey: .namedAt) }
        if forwards { try hello.encode(true, forKey: .forwards) }
    }
}

extension LinkMessage: Encodable {
    private enum CodingKeys: String, CodingKey {
        case type, accounts, apps, busy, costs, origin, id, name, mac, count
        case canChange = "can_change"
        case namedAt = "named_at"
    }

    private struct Line: Decodable {
        var message: LinkMessage?

        init(from decoder: any Decoder) throws {
            let line = try decoder.container(keyedBy: CodingKeys.self)
            func id() throws -> String { try line.decode(String.self, forKey: .id) }
            switch try line.decode(String.self, forKey: .type) {
            case "hello": message = .hello(try LinkHello(from: decoder))
            case "limits": message = .limits(try line.decode([LinkAccount].self, forKey: .accounts))
            case "seats":
                let seats = try MacReport.Seats(from: decoder)
                message = .seats(seats.apps, busy: seats.busy)
            case "costs": message = .costs(try line.decode([String: [LinkCost]].self, forKey: .costs))
            case "usage": message = .usage(try LinkUsage(from: decoder))
            case "sessions": message = .sessions(try LinkSessions(from: decoder))
            case "sessions_wanted": message = .sessionsWanted(try line.decode(Int.self, forKey: .count))
            case "publish": message = .publish(origin: try line.decodeIfPresent(String.self, forKey: .origin))
            case "pair_start":
                let isForMac = try line.decodeIfPresent(Bool.self, forKey: .mac) ?? false
                message = .pairStart(isForMac ? .mac : .phone(canChange: try line.decodeIfPresent(Bool.self, forKey: .canChange) ?? false))
            case "pair_cancel": message = .pairCancel
            case "device_role": message = .deviceRole(id: try id(), canChange: try line.decode(Bool.self, forKey: .canChange))
            case "device_remove": message = .deviceRemove(id: try id())
            case "started": message = .started(id: try id())
            case "result": message = .result(id: try id(), try LinkResult(from: decoder))
            case "change": message = .change(id: try id(), try LinkWish(from: decoder))
            case "rename":
                message = .rename(
                    mac: try line.decode(String.self, forKey: .mac), try line.decode(String.self, forKey: .name),
                    namedAt: try line.decodeIfPresent(Int.self, forKey: .namedAt))
            case "move_hub": message = .moveHub(to: try line.decode(String.self, forKey: .mac))
            case "followed": message = .followed
            default: break
            }
        }
    }

    /// Nil for a message this version doesn't know.
    package static func parse(_ line: Data) throws -> LinkMessage? {
        try JSONDecoder().decode(Line.self, from: line).message
    }

    public func encode(to encoder: any Encoder) throws {
        var line = encoder.container(keyedBy: CodingKeys.self)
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
        }
    }

    /// The message with its line end.
    package func line() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return try encoder.encode(self) + [0x0A]
    }
}

extension LinkEvent: Encodable {
    private enum CodingKeys: String, CodingKey {
        case type, `protocol`, devices, code, ended, mac, count
        case canChange = "can_change"
        case expiresAt = "expires_at"
    }

    public func encode(to encoder: any Encoder) throws {
        var line = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .ready(let ready):
            try line.encode("ready", forKey: .type)
            try line.encode(LinkProtocol.version, forKey: .protocol)
            try ready.encode(to: encoder)
        case .devices(let devices):
            try line.encode("devices", forKey: .type)
            try line.encode(devices, forKey: .devices)
        case .pairing(.code(let code, let guest, let expiresAt)):
            try line.encode("pairing", forKey: .type)
            try line.encode(code, forKey: .code)
            try line.encode(guest == .phone(canChange: true), forKey: .canChange)
            if guest == .mac { try line.encode(true, forKey: .mac) }
            try line.encode(expiresAt, forKey: .expiresAt)
        case .pairing(.ended(let end)):
            try line.encode("pairing", forKey: .type)
            try line.encode(end, forKey: .ended)
        case .request(let request):
            try line.encode("request", forKey: .type)
            try LinkWaiting(id: request.id, kind: request.kind).encode(to: encoder)
            try line.encode(request.expiresAt, forKey: .expiresAt)
        case .macs(let macs):
            try line.encode("macs", forKey: .type)
            try macs.encode(to: encoder)
        case .usage(let news):
            try line.encode("usage", forKey: .type)
            try news.encode(to: encoder)
        case .sessions(let news):
            try line.encode("sessions", forKey: .type)
            try news.encode(to: encoder)
        case .sessionsWanted(let count):
            try line.encode("sessions_wanted", forKey: .type)
            try line.encode(count, forKey: .count)
        case .renamed(let name):
            try line.encode("renamed", forKey: .type)
            try name.encode(to: encoder)
        case .moved(let hub):
            try line.encode("moved", forKey: .type)
            try hub.encode(to: encoder)
        }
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
            default:
                break
            }
        }
    }

    /// Nil for a message this version doesn't know.
    package static func parse(_ line: Data) throws -> LinkEvent? { try JSONDecoder().decode(Line.self, from: line).event }
}
