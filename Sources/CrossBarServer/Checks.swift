import Foundation

/// What a request is for, if it may be asked for like this.
enum Route: Equatable {
    case file(String), limits, refresh, history, burnRate, usage, apps, readChange(String), requestChange(String), mac(MacRoute)

    var requiresChange: Bool {
        switch self {
        case .requestChange: true
        case .file, .limits, .refresh, .history, .burnRate, .usage, .apps, .readChange, .mac: false
        }
    }

    var worksAfterMove: Bool {
        switch self {
        case .file, .limits, .refresh, .history, .burnRate, .usage, .apps, .readChange, .requestChange,
             .mac(.leave), .mac(.archive), .mac(.handOver): true
        case .mac(.pair), .mac(.state), .mac(.read), .mac(.store), .mac(.updates), .mac(.request), .mac(.change),
             .mac(.name), .mac(.invite), .mac(.cancelInvitation), .mac(.hub), .mac(.giveUp): false
        }
    }
}

/// The address a request was sent to. The page's origin follows from it.
enum Address {
    case loopback, published

    var scheme: String { self == .loopback ? "http://" : "https://" }
}

/// A request that passed the checks.
struct Access {
    var route: Route
    /// The Mac, for the requests of one. Pairing goes without.
    var mac: Device?
    /// Whether the browser's user may change accounts, and not only look.
    var canChange = false
}

extension Route {
    /// Paths are compared byte by byte, and so are methods.
    init(method: String, path: String, isFile: (String) -> Bool) throws {
        if isFile(path) {
            self = .file(path)
        } else {
            guard let api = path.removingPrefix("/api/v1/") else { throw Failure.unknownPath }
            switch api {
            case "limits": self = .limits
            case "limits/refresh": self = .refresh
            case "limits/history": self = .history
            case "limits/burn-rate": self = .burnRate
            case "usage": self = .usage
            case "apps": self = .apps
            default:
                if let id = api.removingPrefix("changes/"), Self.isSegment(id) {
                    self = method == "PUT" ? .requestChange(id) : .readChange(id)
                } else if let rest = api.removingPrefix("mac"), let route = Self.macRoute(rest, method) {
                    self = .mac(route)
                } else {
                    throw Failure.unknownPath
                }
            }
        }
        guard allows(method) else { throw Failure.methodNotAllowed }
    }

    private static func isSegment(_ id: String) -> Bool { !id.isEmpty && !id.utf8.contains(UInt8(ascii: "/")) }

    private static func macRoute(_ path: String, _ method: String) -> MacRoute? {
        switch path {
        case "": return .leave
        case "/pair": return .pair
        case "/state": return .state
        case "/usage": return method == "GET" ? .read(.usage) : .store(.usage)
        case "/sessions": return method == "GET" ? .read(.sessions) : .store(.sessions)
        case "/updates": return .updates
        case "/name": return .name
        case "/invite": return method == "DELETE" ? .cancelInvitation : .invite
        case "/hub": return .hub
        case "/hub/archive": return .archive
        case "/hub/hand-over": return .handOver
        case "/hub/give-up": return .giveUp
        default:
            if let id = path.removingPrefix("/requests/") { return isSegment(id) ? .request(id) : nil }
            guard let id = path.removingPrefix("/changes/"), isSegment(id) else { return nil }
            return .change(id)
        }
    }

    private func allows(_ method: String) -> Bool {
        let reads = method == "GET" || method == "HEAD"
        return switch self {
        case .refresh: method == "POST"
        case .mac(let route):
            switch route {
            case .pair, .request, .handOver, .giveUp: method == "POST"
            case .state, .change, .name, .hub: method == "PUT"
            case .invite: method == "POST"
            case .store: method == "PUT"
            case .read, .updates, .archive: method == "GET"
            case .cancelInvitation, .leave: method == "DELETE"
            }
        case .requestChange: method == "PUT"
        case .readChange: reads
        case .file, .limits, .history, .burnRate, .usage, .apps: reads
        }
    }
}

extension String {
    /// What follows `prefix`, compared byte by byte.
    fileprivate func removingPrefix(_ prefix: String) -> String? {
        guard utf8.starts(with: prefix.utf8) else { return nil }
        return String(decoding: utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
    }
}

extension ServerState {
    /// The host of `https://host` or `https://host:port`, lowercase and without the port 443. Nil for anything else.
    static func publishedHost(_ origin: String) -> String? {
        guard let rest = origin.removingPrefix("https://"), !rest.isEmpty, !rest.utf8.contains(UInt8(ascii: "/")) else { return nil }
        return host(rest)
    }

    /// A host in lowercase, without the port that `https` has anyway. Only ASCII letters change.
    private static func host(_ text: String) -> String {
        let lower = text.utf8.map { (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) ? $0 + 32 : $0 }
        let port = Array(":443".utf8)
        let end = lower.count >= port.count && lower.suffix(port.count).elementsEqual(port) ? lower.count - port.count : lower.count
        return String(decoding: lower[..<end], as: UTF8.self)
    }

    /// The rules of every request, in the order in which they apply. Throws a `Failure`, or what the database threw.
    func check(_ head: RequestHead) throws -> Access {
        // The address in the first line of a request to a proxy would count more than `Host`.
        guard !head.hasAuthority, let given = head.headers.single("host").map(Self.host) else { throw Failure.forbiddenHost }
        let address: Address
        if published == given {
            address = .published
        } else if let port, given == "127.0.0.1:\(port)" || given == "localhost:\(port)" {
            address = .loopback
        } else {
            throw Failure.forbiddenHost
        }

        let route = try Route(method: head.method, path: head.path) { page[$0] != nil }
        if case .mac(let macRoute) = route {
            return Access(route: route, mac: try checkMac(macRoute, head.headers))
        }
        guard servesPhones else { throw Failure.unknownPath }
        if case .file = route { return Access(route: route) }

        if head.headers.all("sec-fetch-site").contains(where: { !$0.utf8.elementsEqual("same-origin".utf8) }) {
            throw Failure.forbiddenOrigin
        }
        if head.method == "POST" || head.method == "PUT" {
            // Another service on this Mac's Tailscale name is the same site, but never the same origin.
            guard let origin = head.headers.single("origin")?.removingPrefix(address.scheme), Self.host(origin) == given else {
                throw Failure.forbiddenOrigin
            }
        }

        // Tailscale says who is on the other end, and drops the same header when a browser sends it. A tagged device
        // and a request from the internet have none. Programs on this Mac can make one up.
        guard let login = head.headers.single("tailscale-user-login")?.lowercased(), !login.isEmpty else { throw Failure.notAllowed }
        let isOwner = login == owner
        guard isOwner || guestsMayView else { throw Failure.notAllowed }
        if route.requiresChange, !isOwner { throw Failure.viewOnly }
        return Access(route: route, canChange: isOwner)
    }

    /// The Mac a request comes from. It has a token and never comes from a browser.
    private func checkMac(_ route: MacRoute, _ headers: Headers) throws -> Device? {
        if headers.contains("sec-fetch-site") || headers.contains("origin") { throw Failure.forbiddenOrigin }
        guard servesMacs else { throw Failure.macsOff }
        if route == .pair { return nil }
        guard let token = headers.single("authorization")?.removingPrefix("Bearer "),
              let device = try database.device(tokenHash: Secret.hash(token)), device.mac != nil
        else { throw Failure.notConnected }
        return device
    }
}
