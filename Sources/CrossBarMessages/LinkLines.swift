import Foundation

// The other direction of the messages, for `crossbar-server`, the program that serves invented data while somebody
// works on the page, and for tests. The app hands its server the values themselves.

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

extension LinkMessage {
    private enum CodingKeys: String, CodingKey {
        case type, accounts, apps, busy, costs, origin, id, name, mac, hub, count
        case canChange = "can_change"
        case namedAt = "named_at"
    }

    private struct Line: Decodable {
        var message: LinkMessage?

        init(from decoder: any Decoder) throws {
            struct Hub: Decodable { var id, name, origin: String }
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
            case "take_over":
                let hub = try line.decode(Hub.self, forKey: .hub)
                message = .takeOver(id: hub.id, name: hub.name, origin: hub.origin)
            case "stop_taking_over": message = .stopTakingOver
            default: break
            }
        }
    }

    /// Nil for a message this version doesn't know.
    package static func parse(_ line: Data) throws -> LinkMessage? {
        // The archive stays as it came.
        if let object = try JSONSerialization.jsonObject(with: line) as? [String: Any], object["type"] as? String == "take_page",
           let archive = object["archive"] as? [String: Any] {
            return .takePage(try JSONSerialization.data(withJSONObject: archive))
        }
        return try JSONDecoder().decode(Line.self, from: line).message
    }
}

extension LinkEvent: Encodable {
    private enum LineKeys: String, CodingKey {
        case type, `protocol`, devices, code, ended, mac, step, token, count
        case canChange = "can_change"
        case expiresAt = "expires_at"
    }

    public func encode(to encoder: any Encoder) throws {
        var line = encoder.container(keyedBy: LineKeys.self)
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
        case .takingOver(.begun(let token)):
            try line.encode("hub", forKey: .type)
            try line.encode("begun", forKey: .step)
            try line.encode(token, forKey: .token)
        case .takingOver(.tookPage):
            try line.encode("hub", forKey: .type)
            try line.encode("taken", forKey: .step)
        }
    }
}
