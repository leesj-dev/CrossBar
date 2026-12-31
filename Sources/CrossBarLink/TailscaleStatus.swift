import Foundation

/// What `tailscale status --json --peers=false` says about this Mac. Every field can be missing, and none of it is
/// logged, because it names the user's devices.
struct TailscaleStatus: Decodable, Equatable {
    struct Device: Decodable, Equatable {
        var DNSName: String?
        var UserID: Int?
    }
    struct Profile: Decodable, Equatable { var LoginName: String? }
    struct Tailnet: Decodable, Equatable { var MagicDNSEnabled: Bool? }

    var BackendState: String?
    var `Self`: Device?
    var CertDomains: [String]?
    var CurrentTailnet: Tailnet?
    /// By user id.
    var User: [String: Profile]?

    /// This Mac's name, without the dot at its end.
    var host: String? {
        guard let name = `Self`?.DNSName, !name.isEmpty else { return nil }
        return name.hasSuffix(".") ? String(name.dropLast()) : name
    }

    /// The login of this Mac's user, which Tailscale puts on the requests from their devices.
    var login: String? { `Self`?.UserID.flatMap { User?[String($0)]?.LoginName } }

    /// Nil when a page can be published. Nothing is published before HTTPS is on: the command would print a link
    /// and wait.
    var obstacle: PhoneAddress? {
        switch BackendState {
        case "Running":
            guard let host, CurrentTailnet?.MagicDNSEnabled == true, CertDomains?.contains(host) == true else { return .needsHTTPS }
            return nil
        case "NeedsLogin": return .signedOut
        case "NeedsMachineAuth": return .awaitingApproval
        case "Starting": return .connecting
        default: return .off
        }
    }
}

/// What `tailscale serve status --json` lists: everything this Mac publishes, also for other services.
struct TailscaleServices: Decodable, Equatable {
    struct Port: Decodable, Equatable {}
    struct Site: Decodable, Equatable {
        struct Handler: Decodable, Equatable { var Proxy: String? }
        var Handlers: [String: Handler]?
    }
    /// What a command that is still running publishes.
    struct Session: Decodable, Equatable {
        var TCP: [String: Port]?
        var Web: [String: Site]?
        var AllowFunnel: [String: Bool]?
    }

    var TCP: [String: Port]?
    var Web: [String: Site]?
    var AllowFunnel: [String: Bool]?
    var Foreground: [String: Session]?

    private var sessions: [Session] { [Session(TCP: TCP, Web: Web, AllowFunnel: AllowFunnel)] + (Foreground.map { Array($0.values) } ?? []) }

    var usedPorts: Set<Int> {
        Set(sessions.flatMap { session in
            let named = Array((session.Web ?? [:]).keys) + Array((session.AllowFunnel ?? [:]).keys)
            return Array((session.TCP ?? [:]).keys) + named.compactMap { $0.split(separator: ":").last.map(String.init) }
        }.compactMap(Int.init))
    }

    func leads(from host: String, port: Int, to target: String) -> Bool {
        sessions.contains { $0.Web?["\(host):\(port)"]?.Handlers?["/"]?.Proxy == target }
    }

    /// Tailscale can also open 8443 to the internet. A port it has opened counts as used, so the page never gets it.
    static let ports = 8443...8452

    /// The port the phones know, or the first free one when they know none. Nil when it is taken.
    func port(saved: Int?) -> Int? {
        let used = usedPorts
        guard let saved, Self.ports.contains(saved) else { return Self.ports.first { !used.contains($0) } }
        return used.contains(saved) ? nil : saved
    }
}
