import Foundation

/// Where the main Mac is and what this Mac shows itself with.
public struct MainMac: Decodable, Equatable, Sendable {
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

/// The link Add Mac shows: the main Mac's address with a one-time code after `#`.
public struct MainMacInvitation: Equatable, Sendable {
    public var origin: String
    public var code: String

    public init(origin: String, code: String) {
        self.origin = origin
        self.code = code
    }

    /// Nil unless it is such a link. The code and the token only ever travel encrypted.
    public init?(_ text: String) {
        guard let parts = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.path.isEmpty || parts.path == "/",
              let code = parts.fragment, !code.isEmpty, code.count <= 20
        else { return nil }
        self.init(origin: "https://\(host)" + (parts.port.map { ":\($0)" } ?? ""), code: code)
    }
}

public struct MainMacError: LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Sends one request and returns the answer's status and body.
public protocol MacTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (status: Int, body: Data)
}

/// Follows no redirect, so the token goes nowhere but to the main Mac, and keeps nothing.
public final class MacURLSession: NSObject, MacTransport, URLSessionTaskDelegate {
    private let session: URLSession

    override public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration)
    }

    public func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        let (data, response) = try await session.data(for: request, delegate: self)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }

    public func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}

/// This Mac's side of its connection to the main Mac: tells it what changes here, learns about the other Macs and
/// takes requests. It takes the messages that `LinkServer` takes, so whoever sends them needn't know which it is.
@MainActor
public final class MainMacLink {
    public enum Status: Equatable, Sendable {
        case connecting
        case connected
        /// The main Mac is off or asleep, CrossBar isn't open there, or Tailscale is off on either one.
        case unreachable
        /// It doesn't know this Mac any more.
        case removed
        /// Another Mac is the hub now.
        case moved
        /// Other Macs can't connect to it now.
        case off
        case otherVersion
    }

    public struct Timing: Sendable {
        /// An answer to a request for news takes 25 seconds when there are none.
        var news: TimeInterval = 40
        var request: TimeInterval = 15
        /// A month of costs on a slow connection.
        var report: TimeInterval = 60
        var retries: [Duration] = [1, 2, 5, 10, 30].map { .seconds($0) }
        /// Between tries to leave a hub that has moved.
        var leaving: [Duration] = [1, 2, 5, 10, 30, 60, 300].map { .seconds($0) }
        /// Between tries when only the user can change something.
        var look: Duration = .seconds(60)
        /// How long a result is worth sending. The main Mac waits 3 minutes for one.
        var result: Duration = .seconds(180)
        /// How long an approved request may take to begin here.
        var begin = 30

        public init() {}

        func retry(_ failures: Int) -> Duration { retries[min(failures, retries.count) - 1] }
    }

    public private(set) var status = Status.connecting
    /// The other Macs as last heard of, with the changes this Mac asked for.
    public private(set) var macs = LinkMacs()
    /// What they used, as last heard of.
    public private(set) var usage: OtherMacsUsage
    /// Called when `status` or `macs` changed.
    public var didChange: () -> Void = {}
    public var usageDidChange: () -> Void = {}
    /// The main Mac wants to know everything. Whoever is called sends it at once.
    public var onWantsState: () -> Void = {}
    /// A request that the main Mac has approved. It is due now.
    public var onRequest: (LinkRequest) -> Void = { _ in }

    /// The name of this Mac that was chosen last, perhaps on another one.
    public var onName: (LinkOwnName) -> Void = { _ in }
    /// This Mac is to become the hub.
    public var onTakeOver: (LinkHubMove) -> Void = { _ in }
    /// The hub is this Mac now. The token stays the same.
    public var onMoved: (MainMac) -> Void = { _ in }
    /// Whether the hub's version knows names, invitations and moves.
    public private(set) var isCurrent = false

    public let main: MainMac
    private var name: LinkOwnName
    private let transport: any MacTransport
    private let timing: Timing
    private let log: @Sendable (String) -> Void

    private var listening: Task<Void, Never>?
    private var sending: Task<Void, Never>?
    private var report = MacReport()
    /// What this Mac used and the main Mac doesn't know yet.
    private var used: LinkUsage?
    private var asking: Task<Void, Never>?
    /// The revision of the others' usage that the news spoke of.
    private var wanted = ""
    private var results: [(id: String, result: LinkResult, until: ContinuousClock.Instant)] = []
    /// The requests carried out here, whose results go to the main Mac.
    private var approved: Set<String> = []
    /// The requests whose approval is under way.
    private var beginning: Set<String> = []
    /// The changes that the main Mac has listed.
    private var listed: Set<String> = []
    /// The request for news that is waiting now, and the waits between tries. `look` ends them.
    private var question: Task<(status: Int, body: Data)?, Never>?
    private var naps: [Task<Void, Never>] = []

    public init(
        main: MainMac, macName: String, namedAt: Int = 0, usage: OtherMacsUsage = OtherMacsUsage(), transport: any MacTransport = MacURLSession(), timing: Timing = Timing(),
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.main = main
        name = LinkOwnName(name: macName, namedAt: namedAt)
        self.usage = usage
        self.transport = transport
        self.timing = timing
        self.log = log
    }

    // MARK: Connecting

    /// Uses up the code of the link and returns what this Mac connects with from now on.
    public static func connect(
        _ invitation: MainMacInvitation, macID: UUID, macName: String, namedAt: Int = 0, transport: any MacTransport = MacURLSession()
    ) async throws -> MainMac {
        struct Body: Encodable {
            struct Mac: Encodable { var id, name: String }
            var `protocol` = LinkProtocol.version
            var code: String
            var mac: Mac
            var named_at: Int?
        }
        struct Paired: Decodable {
            struct Mac: Decodable { var id, name: String }
            var token: String
            var mac: Mac
        }
        let body = Body(code: invitation.code, mac: .init(id: macID.uuidString.lowercased(), name: macName), named_at: namedAt > 0 ? namedAt : nil)
        let request = try Self.request("POST", invitation.origin, "/pair", body: JSONEncoder().encode(body), timeout: 15)
        let answer: (status: Int, body: Data)
        do {
            answer = try await transport.send(request)
        } catch {
            throw MainMacError("Can't reach that Mac. Make sure CrossBar is open on it and both Macs use Tailscale.")
        }
        guard answer.status == 200, let paired = try? JSONDecoder().decode(Paired.self, from: answer.body) else {
            throw MainMacError(Refusal(answer.body)?.error ?? "CrossBar can't read that Mac's answer. Update CrossBar on both Macs.")
        }
        return MainMac(origin: invitation.origin, id: paired.mac.id, name: paired.mac.name, token: paired.token)
    }

    public func start() {
        guard listening == nil else { return }
        listening = Task { [weak self] in await self?.listen() }
    }

    public func stop() {
        listening?.cancel()
        sending?.cancel()
        asking?.cancel()
        naps.forEach { $0.cancel() }
    }

    /// Tells the main Mac that this one leaves. It works without that too: the main Mac shows it as off.
    public func leave() async {
        stop()
        _ = try? await send("DELETE", "", timeout: timing.request)
    }

    /// Leaves a hub that has moved, whose server may just be starting over. It waits for the Macs that still need it.
    public func leaveMoved() async {
        stop()
        for wait in timing.leaving {
            if let answer = try? await send("DELETE", "", timeout: timing.request), answer.status < 500 { return }
            try? await Task.sleep(for: wait)
        }
    }

    /// Something may have changed, such as the network after sleep: tries now rather than later.
    public func look() {
        question?.cancel()
        naps.forEach { $0.cancel() }
    }

    // MARK: Sending

    /// Only what the main Mac can use goes out. It arrives in order, also after a while without a connection.
    public func send(_ message: LinkMessage) {
        switch message {
        case .limits(let accounts): report.accounts = accounts
        case .seats(let apps, let busy): report.seats = .init(apps: apps, busy: busy)
        case .costs(let costs): report.costs = costs
        case .usage(let usage): put(usage)
        case .result(let id, let result):
            guard approved.remove(id) != nil else { return }
            results.append((id, result, .now + timing.result))
        case .change(let id, let wish):
            Task { await ask(id, wish) }
            return
        case .hello, .publish, .pairStart, .pairCancel, .deviceRole, .deviceRemove, .started, .rename, .moveHub, .followed, .takeOver, .takePage, .stopTakingOver: return
        }
        deliver()
    }

    /// The user chose another name for this Mac.
    public func rename(_ next: LinkOwnName) {
        guard next != name else { return }
        name = next
        report.isRenamed = true
        deliver()
    }

    /// Nothing more comes from this hub.
    private var isOver: Bool { status == .removed || status == .moved }

    // MARK: Asking the hub

    private struct Nothing: Encodable {}

    /// Sends a request that the user waits for. Throws what to tell them.
    private func demand(_ method: String, _ path: String, body: some Encodable) async throws -> Data {
        let answer: (status: Int, body: Data)
        do {
            answer = try await send(method, path, body: body, timeout: timing.request)
        } catch {
            throw MainMacError("Can't reach \(main.name). Make sure CrossBar is open on it and both Macs use Tailscale.")
        }
        guard answer.status == 200 else {
            let refusal = Refusal(answer.body)
            throw MainMacError(refusal?.code == "unknown_path" ? "Update CrossBar on \(main.name) first." : refusal?.error ?? "\(main.name) didn't accept this.")
        }
        return answer.body
    }

    /// A link that connects one more Mac to the hub.
    public func invite() async throws -> (link: String, expiresAt: Int) {
        struct Invitation: Decodable {
            var code: String
            var expires_at: Int
        }
        let body = try await demand("POST", "/invite", body: Nothing())
        guard let invitation = try? JSONDecoder().decode(Invitation.self, from: body) else { throw MainMacError("Update CrossBar on both Macs.") }
        return ("\(main.origin)/#\(invitation.code)", invitation.expires_at)
    }

    public func cancelInvitation() async { _ = try? await send("DELETE", "/invite", timeout: timing.request) }

    public func rename(mac: String, _ name: String) async throws {
        _ = try await demand("PUT", "/name", body: ["mac": mac, "name": name])
    }

    public func moveHub(to mac: String) async throws { _ = try await demand("PUT", "/hub", body: ["mac": mac]) }

    // MARK: Becoming the hub

    /// A part of what the hub knows. `content` goes to this Mac's server as it is.
    public struct ArchivePage: Sendable {
        public var content: Data
        public var servesPhone: Bool
        public var next: String?
    }

    public func archive(after: String, since: Int?) async throws -> ArchivePage {
        struct Head: Decodable {
            var phone: Bool
            var next: String?
        }
        let answer = try await send("GET", "/hub/archive?after=\(after)" + (since.map { "&since=\($0)" } ?? ""), timeout: timing.report)
        guard answer.status == 200, let head = try? JSONDecoder().decode(Head.self, from: answer.body) else {
            throw MainMacError(Refusal(answer.body)?.error ?? "\(main.name) didn't send its history.")
        }
        return ArchivePage(content: answer.body, servesPhone: head.phone, next: head.next)
    }

    /// Makes this Mac the hub. Throws a `MainMacError` when the hub refuses; after any other error nobody knows
    /// whether it agreed.
    public func handOver(origin: String, token: String) async throws {
        let answer = try await send("POST", "/hub/hand-over", body: ["origin": origin, "token": token], timeout: timing.request)
        guard answer.status == 200 else {
            guard let refusal = Refusal(answer.body), answer.status < 500 else { throw URLError(.badServerResponse) }
            throw MainMacError(refusal.error)
        }
    }

    public func giveUp(_ message: String) async {
        _ = try? await send("POST", "/hub/give-up", body: ["message": message], timeout: timing.request)
    }

    private func deliver() {
        guard sending == nil, !isOver else { return }
        sending = Task { [weak self] in
            await self?.empty()
            self?.sending = nil
        }
    }

    private func put(_ usage: LinkUsage) {
        used = LinkUsage(days: (used?.days ?? [:]).merging(usage.days) { $1 }, allDays: usage.allDays)
    }

    /// Reports go before results, so everyone has the new state when they read that a request is done.
    private func empty() async {
        var failures = 0
        while !Task.isCancelled, !isOver {
            results.removeAll { $0.until < .now }
            let isDelivered: Bool
            if !report.isEmpty {
                let current = report
                report = MacReport()
                isDelivered = await deliver(current)
                if !isDelivered { report.putBack(current) }
            } else if let next = results.first {
                isDelivered = await deliver(next.result, of: next.id)
                if isDelivered { results.removeFirst() }
            } else if let piece = used?.pieces().first {
                used = piece.days.count < used?.days.count ?? 0 ? used.map { rest in
                    LinkUsage(days: rest.days.filter { piece.days[$0.key] == nil }, allDays: rest.allDays)
                } : nil
                isDelivered = await deliver(piece)
                if !isDelivered { put(LinkUsage(days: piece.days.merging(used?.days ?? [:]) { $1 }, allDays: used?.allDays ?? piece.allDays)) }
            } else {
                return
            }
            failures = isDelivered ? 0 : failures + 1
            if !isDelivered { await nap(status == .otherVersion ? timing.look : timing.retry(failures)) }
        }
    }

    private func deliver(_ report: MacReport) async -> Bool {
        struct Body: Encodable {
            var report: MacReport
            var name: LinkOwnName
            enum Keys: String, CodingKey {
                case `protocol`, now, name, accounts, seats, costs
                case isAll = "is_all"
                case namedAt = "named_at"
                case canMove = "can_move"
            }
            func encode(to encoder: any Encoder) throws {
                var body = encoder.container(keyedBy: Keys.self)
                try body.encode(LinkProtocol.version, forKey: .protocol)
                try body.encode(Int(Date().timeIntervalSince1970), forKey: .now)
                try body.encode(name.name, forKey: .name)
                try body.encode(name.namedAt, forKey: .namedAt)
                try body.encode(true, forKey: .canMove)
                try body.encode(report.isAll, forKey: .isAll)
                try body.encodeIfPresent(report.accounts, forKey: .accounts)
                try body.encodeIfPresent(report.seats, forKey: .seats)
                try body.encodeIfPresent(report.costs, forKey: .costs)
            }
        }
        guard let answer = try? await send("PUT", "/state", body: Body(report: report, name: name), timeout: timing.report)
        else { return false }
        if answer.status == 200 {
            // The news said nothing about the version.
            if status == .otherVersion { update(.connected) }
            return true
        }
        return isRefusedForGood(answer)
    }

    private func deliver(_ usage: LinkUsage) async -> Bool {
        guard let answer = try? await send("PUT", "/usage", body: usage, timeout: timing.report) else { return false }
        return answer.status == 200 || isRefusedForGood(answer)
    }

    /// Whether sending the same again would not help. The next change is another try.
    private func isRefusedForGood(_ answer: (status: Int, body: Data)) -> Bool {
        refused(answer)
        return answer.status == 400 || answer.status == 413
    }

    private func deliver(_ result: LinkResult, of id: String) async -> Bool {
        guard let answer = try? await send("POST", "/requests/\(id)", body: result, timeout: timing.request) else { return false }
        return answer.status < 500
    }

    private func ask(_ id: String, _ wish: LinkWish) async {
        note(LinkChange(id: id, state: .waiting))
        let answer = try? await send("PUT", "/changes/\(id)", body: wish, timeout: timing.request)
        // The news can have been faster, and it knows more.
        guard macs.changes.first(where: { $0.id == id })?.state == .waiting else { return }
        guard let answer else {
            guard !listed.contains(id) else { return }
            // It may still have arrived, and then the news will say so.
            return note(LinkChange(id: id, state: .unknown, message: "Can't reach \(main.name). Check which account is in use."))
        }
        if let change = try? JSONDecoder().decode(LinkChange.self, from: answer.body) { return note(change) }
        note(LinkChange(id: id, state: .failed, message: Refusal(answer.body)?.error ?? "\(main.name) didn't accept this change."))
    }

    private func note(_ change: LinkChange) {
        var next = macs
        next.changes.removeAll { $0.id == change.id }
        next.changes.append(change)
        update(macs: next)
    }

    // MARK: Listening

    private func listen() async {
        var version = ""
        var failures = 0
        while !Task.isCancelled, !isOver {
            let question = Task { [version, timing] in try? await send("GET", "/updates?after=\(version)", timeout: timing.news) }
            self.question = question
            let answer = await withTaskCancellationHandler { await question.value } onCancel: { question.cancel() }
            guard !Task.isCancelled else { return }
            if question.isCancelled { continue }
            switch answer?.status {
            case 204:
                failures = 0
                update(.connected)
            case 200:
                guard let news = (answer?.body).flatMap({ try? JSONDecoder().decode(MainMacNews.self, from: $0) }) else {
                    update(.otherVersion)
                    await nap(timing.look)
                    continue
                }
                failures = 0
                version = news.version
                take(news)
            default:
                failures += 1
                if let answer { refused(answer) } else if failures > 1 || status == .connecting { update(.unreachable) }
                let isUpToTheUser = status == .off || status == .otherVersion
                await nap(isUpToTheUser ? timing.look : timing.retry(failures))
            }
        }
    }

    private func take(_ news: MainMacNews) {
        let known = Set(news.macs.changes.map(\.id))
        var next = news.macs
        next.changes += macs.changes.filter { !known.contains($0.id) }.compactMap { change in
            // Asked for a moment ago, or refused.
            guard listed.contains(change.id) else { return change }
            // The main Mac was started over while the change was under way.
            return change.isOpen ? LinkChange(id: change.id, state: .unknown) : nil
        }
        listed = known
        isCurrent = news.own != nil
        update(macs: next)
        update(.connected)
        if let own = news.own, own.namedAt > name.namedAt {
            name = own
            onName(own)
        }
        if news.takeOver, let move = news.macs.move { onTakeOver(move) }
        if news.wantsState {
            report.isAll = true
            onWantsState()
            deliver()
        }
        wanted = news.usage
        if wanted != usage.revision { askForUsage() }
        for waiting in news.requests where !approved.contains(waiting.id) && !beginning.contains(waiting.id) {
            Task { await begin(waiting) }
        }
    }

    private func askForUsage() {
        guard asking == nil else { return }
        asking = Task { [weak self] in
            await self?.followUsage()
            self?.asking = nil
        }
    }

    /// Asks until the main Mac has nothing more, and again if there was other news meanwhile.
    private func followUsage() async {
        var next = usage
        var failures = 0
        var known = ""
        while !Task.isCancelled, !isOver {
            if known.isEmpty { known = wanted }
            let answer = try? await send("GET", "/usage?after=\(next.revision)", timeout: timing.report)
            guard !Task.isCancelled else { return }
            guard answer?.status == 200, let news = (answer?.body).flatMap({ try? JSONDecoder().decode(LinkUsageNews.self, from: $0) })
            else {
                failures += 1
                await nap(timing.retry(failures))
                continue
            }
            failures = 0
            next.take(news)
            guard news.isLast else { continue }
            usage = next
            usageDidChange()
            if known == wanted { return }
            known = ""
        }
    }

    /// Nothing runs before the main Mac has agreed, which it does once and in time.
    private func begin(_ waiting: LinkWaiting) async {
        struct Started: Encodable { var status = "started" }
        guard waiting.kind != nil else { return }
        beginning.insert(waiting.id)
        defer { beginning.remove(waiting.id) }
        var answer: (status: Int, body: Data)?
        for attempt in 0..<3 where answer == nil && !Task.isCancelled {
            if attempt > 0 { await nap(timing.retry(1)) }
            answer = try? await send("POST", "/requests/\(waiting.id)", body: Started(), timeout: timing.request)
        }
        guard answer?.status == 200, !Task.isCancelled,
              let request = waiting.request(expiresAt: Int(Date().timeIntervalSince1970) + timing.begin)
        else { return log("a request was not approved") }
        approved.insert(waiting.id)
        onRequest(request)
    }

    // MARK: Requests

    /// What the main Mac says when it does nothing.
    private struct Refusal: Decodable {
        struct Hub: Decodable { var id, name, origin: String }
        var code: String
        var error: String
        /// With `moved`.
        var hub: Hub?
        init?(_ body: Data) {
            guard let refusal = try? JSONDecoder().decode(Refusal.self, from: body) else { return nil }
            self = refusal
        }
    }

    private func refused(_ answer: (status: Int, body: Data)) {
        let refusal = Refusal(answer.body)
        if refusal?.code == "moved", let hub = refusal?.hub, MainMacInvitation("\(hub.origin)/#x") != nil {
            guard !isOver else { return }
            update(.moved)
            return onMoved(MainMac(origin: hub.origin, id: hub.id, name: hub.name, token: main.token))
        }
        let next: Status = switch refusal?.code {
        case "not_paired": .removed
        case "macs_off": .off
        // An API of another version is at another path.
        case "other_version", "unknown_path", "method_not_allowed": .otherVersion
        default: .unreachable
        }
        // One report that isn't accepted says nothing about the connection.
        if next == .unreachable, answer.status == 400 || answer.status == 413 { return log("a report was refused (\(answer.status))") }
        update(next)
    }

    private func update(_ next: Status) {
        guard next != status else { return }
        log("the main Mac: \(next)")
        status = next
        didChange()
    }

    private func update(macs next: LinkMacs) {
        guard next != macs else { return }
        macs = next
        didChange()
    }

    private func nap(_ time: Duration) async {
        let nap = Task { _ = try? await Task.sleep(for: time) }
        naps.append(nap)
        await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
        naps.removeAll { $0 == nap }
    }

    private func send(_ method: String, _ path: String, body: some Encodable, timeout: TimeInterval) async throws -> (status: Int, body: Data) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return try await transport.send(Self.request(
            method, main.origin, path, token: main.token, body: encoder.encode(body), timeout: timeout))
    }

    private func send(_ method: String, _ path: String, timeout: TimeInterval) async throws -> (status: Int, body: Data) {
        try await transport.send(Self.request(method, main.origin, path, token: main.token, timeout: timeout))
    }

    private static func request(
        _ method: String, _ origin: String, _ path: String, token: String? = nil, body: Data? = nil, timeout: TimeInterval
    ) throws -> URLRequest {
        guard let url = URL(string: "\(origin)/api/v1/mac\(path)") else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        request.httpShouldHandleCookies = false
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }
}
