@_exported import CrossBarMessages
import Foundation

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
        var news = TimeInterval(MacTiming.online)
        var request: TimeInterval = 15
        /// A month of costs on a slow connection.
        var report = TimeInterval(MacTiming.report)
        var retries: [Duration] = [1, 2, 5, 10, 30].map { .seconds($0) }
        /// Between tries to leave a hub that has moved.
        var leaving: [Duration] = [1, 2, 5, 10, 30, 60, 300].map { .seconds($0) }
        /// Between tries when only the user can change something.
        var look: Duration = .seconds(60)
        /// How long a result is worth sending. The main Mac waits 3 minutes for one.
        var result: Duration = .seconds(MacTiming.change)
        /// How long an approved request may take to begin here.
        var begin = MacTiming.request

        public init() {}

        func retry(_ failures: Int) -> Duration { retries[min(failures, retries.count) - 1] }
    }

    public private(set) var status = Status.connecting
    /// The other Macs as last heard of, with the changes this Mac asked for.
    public private(set) var macs = LinkMacs()
    /// What they used and their sessions, as last heard of.
    public private(set) var known: OtherMacsContent
    /// Called when `status` or `macs` changed.
    public var didChange: () -> Void = {}
    /// Called when `known` changed.
    public var knownDidChange: () -> Void = {}
    /// The main Mac wants to know everything. Whoever is called sends it at once.
    public var onWantsState: () -> Void = {}
    /// Another Mac wants to see this many of the sessions here.
    public var onSessionsWanted: (Int) -> Void = { _ in }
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

    private var isStopped = false
    /// The main Mac refused a report as another version's. The news doesn't say so.
    private var isOtherVersion = false
    private var listening: Task<Void, Never>?
    private var sending: Task<Void, Never>?
    private var report = MacReport()
    /// What the main Mac doesn't know yet about this one.
    private var usage: LinkUsage?
    private var sessions: LinkSessions?
    private var asking: Task<Void, Never>?
    private var askingSessions: Task<Void, Never>?
    /// The revisions that the news spoke of. An older CrossBar on the main Mac has none for sessions.
    private var wantedUsage = ""
    private var wantedSessions: String?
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
        main: MainMac, macName: String, namedAt: Int = 0, known: OtherMacsContent = OtherMacsContent(),
        transport: any MacTransport = MacURLSession(), timing: Timing = Timing(),
        log: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.main = main
        name = LinkOwnName(name: macName, namedAt: namedAt)
        self.known = known
        self.transport = transport
        self.timing = timing
        self.log = log
    }

    // MARK: Connecting

    /// Uses up the code of the link and returns what this Mac connects with from now on.
    public static func connect(
        _ invitation: MainMacInvitation, macID: UUID, macName: String, namedAt: Int = 0, transport: any MacTransport = MacURLSession()
    ) async throws -> MainMac {
        let body = MacAPI.Pair(code: invitation.code, mac: .init(id: macID.uuidString.lowercased(), name: macName), named_at: namedAt > 0 ? namedAt : nil)
        let request = try Self.request("POST", invitation.origin, "/pair", body: JSONEncoder().encode(body), timeout: 15)
        let answer: (status: Int, body: Data)
        do {
            answer = try await transport.send(request)
        } catch {
            throw MainMacError("Can't reach that Mac. Make sure CrossBar is open on it and both Macs use Tailscale.")
        }
        guard answer.status == 200, let paired = try? JSONDecoder().decode(MacAPI.Paired.self, from: answer.body) else {
            throw MainMacError(MacAPI.Refusal(answer.body)?.error ?? "CrossBar can't read that Mac's answer. Update CrossBar on both Macs.")
        }
        return MainMac(origin: invitation.origin, id: paired.mac.id, name: paired.mac.name, token: paired.token)
    }

    public func start() {
        guard listening == nil else { return }
        listening = Task { [weak self] in await self?.listen() }
    }

    public func stop() {
        isStopped = true
        listening?.cancel()
        sending?.cancel()
        asking?.cancel()
        askingSessions?.cancel()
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
        case .sessionsWanted(let count): report.sessionsWanted = count
        case .usage(let next): usage = usage?.followed(by: next) ?? next
        case .sessions(let next): sessions = sessions?.followed(by: next) ?? next
        case .result(let id, let result):
            guard approved.remove(id) != nil else { return }
            results.append((id, result, .now + timing.result))
        case .change(let id, let wish):
            Task { await ask(id, wish) }
            return
        case .hello, .publish, .pairStart, .pairCancel, .deviceRole, .deviceRemove, .started, .rename,
             .moveHub, .followed: return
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
    private var isOver: Bool { isStopped || status == .removed || status == .moved }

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
            let refusal = MacAPI.Refusal(answer.body)
            throw MainMacError(refusal?.code == MacCode.unknownPath
                ? "Update CrossBar on \(main.name) first."
                : refusal?.error ?? "\(main.name) didn't accept this.")
        }
        return answer.body
    }

    /// A link that connects one more Mac to the hub.
    public func invite() async throws -> (link: String, expiresAt: Int) {
        let body = try await demand("POST", "/invite", body: Nothing())
        guard let invitation = try? JSONDecoder().decode(MacAPI.Invitation.self, from: body) else { throw MainMacError("Update CrossBar on both Macs.") }
        return ("\(main.origin)/#\(invitation.code)", invitation.expires_at)
    }

    public func cancelInvitation() async { _ = try? await send("DELETE", "/invite", timeout: timing.request) }

    public func rename(mac: String, _ name: String) async throws {
        _ = try await demand("PUT", "/name", body: MacAPI.Rename(mac: mac, name: name))
    }

    public func moveHub(to mac: String) async throws { _ = try await demand("PUT", "/hub", body: MacAPI.Move(mac: mac)) }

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
            throw MainMacError(MacAPI.Refusal(answer.body)?.error ?? "\(main.name) didn't send its history.")
        }
        return ArchivePage(content: answer.body, servesPhone: head.phone, next: head.next)
    }

    /// Makes this Mac the hub. Throws a `MainMacError` when the hub refuses; after any other error nobody knows
    /// whether it agreed.
    public func handOver(origin: String, token: String) async throws {
        let answer = try await send("POST", "/hub/hand-over", body: MacAPI.Offer(origin: origin, token: token), timeout: timing.request)
        guard answer.status == 200 else {
            guard let refusal = MacAPI.Refusal(answer.body), answer.status < 500 else { throw URLError(.badServerResponse) }
            throw MainMacError(refusal.error)
        }
    }

    public func giveUp(_ message: String) async {
        _ = try? await send("POST", "/hub/give-up", body: MacAPI.GiveUp(message: message), timeout: timing.request)
    }

    private func deliver() {
        guard sending == nil, !isOver else { return }
        sending = Task { [weak self] in
            await self?.empty()
            self?.sending = nil
        }
    }

    /// Reports go before results, so everyone has the new state when they read that a request is done.
    private func empty() async {
        var failures = 0
        // A piece of usage that never arrives in time must not keep the sessions back.
        var isSessionsTurn = false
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
            } else if sessions != nil, wantedSessions != nil, isSessionsTurn || usage == nil {
                isDelivered = await deliver(\.sessions, to: "/sessions")
                isSessionsTurn = false
            } else if usage != nil {
                isDelivered = await deliver(\.usage, to: "/usage")
                isSessionsTurn = !isDelivered
            } else {
                return
            }
            failures = isDelivered ? 0 : failures + 1
            if !isDelivered { await nap(status == .otherVersion ? timing.look : timing.retry(failures)) }
        }
    }

    private func deliver(_ report: MacReport) async -> Bool {
        let message = MacReportMessage(now: Int(Date().timeIntervalSince1970), name: name, report: report)
        guard let answer = try? await send("PUT", "/state", body: message, timeout: timing.report)
        else { return false }
        if answer.status == 200 {
            if isOtherVersion { (isOtherVersion, status) = (false, .connected); didChange() }
            return true
        }
        let isForGood = isRefusedForGood(answer)
        isOtherVersion = status == .otherVersion
        return isForGood
    }

    /// Sends the first piece of it. The rest waits for its next turn, and so does the piece if it didn't arrive.
    private func deliver(_ waiting: ReferenceWritableKeyPath<MainMacLink, LinkDays<some Any>?>, to path: String) async -> Bool {
        guard let all = self[keyPath: waiting], let piece = all.pieces().first else { return true }
        let rest = LinkDays(days: all.days.filter { piece.days[$0.key] == nil }, allDays: all.allDays)
        self[keyPath: waiting] = rest.days.isEmpty ? nil : rest
        if let answer = try? await send("PUT", path, body: piece, timeout: timing.report),
           answer.status == 200 || isRefusedForGood(answer) { return true }
        self[keyPath: waiting] = self[keyPath: waiting].map(piece.followed) ?? piece
        return false
    }

    /// Whether sending the same again would not help. The next change is another try.
    private func isRefusedForGood(_ answer: (status: Int, body: Data)) -> Bool {
        refused(answer)
        return answer.status == 400 || answer.status == 413
    }

    private func deliver(_ result: LinkResult, of id: String) async -> Bool {
        guard let answer = try? await send("POST", "/requests/\(id)", body: result, timeout: timing.request) else { return false }
        return answer.status < 500 && answer.status != 408
    }

    private func ask(_ id: String, _ wish: LinkWish) async {
        // Also after this Mac was removed: the refusal is the answer.
        guard !isStopped else { return }
        note(LinkChange(id: id, state: .waiting))
        guard !isStopped else { return }
        let answer = try? await send("PUT", "/changes/\(id)", body: wish, timeout: timing.request)
        // The news can have been faster, and it knows more.
        guard !isStopped, macs.changes.first(where: { $0.id == id })?.state == .waiting else { return }
        guard let answer else {
            guard !listed.contains(id) else { return }
            // It may still have arrived, and then the news will say so.
            return note(LinkChange(id: id, state: .unknown, message: "Can't reach \(main.name). Check which account is in use."))
        }
        if let change = try? JSONDecoder().decode(LinkChange.self, from: answer.body) { return note(change) }
        note(LinkChange(id: id, state: .failed, message: MacAPI.Refusal(answer.body)?.error ?? "\(main.name) didn't accept this change."))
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
            guard !Task.isCancelled, !isOver else { return }
            if question.isCancelled { continue }
            switch answer?.status {
            case 204:
                failures = 0
                update(isOtherVersion ? .otherVersion : .connected)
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
        update(isOtherVersion ? .otherVersion : .connected)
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
        (wantedUsage, wantedSessions) = (news.usage, news.sessions)
        askForNews()
        // Earlier hubs omit the count or send zero until somebody asks for more.
        onSessionsWanted(max(LinkSession.first, news.sessionsWanted))
        // They wait until the main Mac is known to take them.
        if sessions != nil { deliver() }
        for waiting in news.requests where !approved.contains(waiting.id) && !beginning.contains(waiting.id) {
            Task { await begin(waiting) }
        }
    }

    /// A refused usage update must not hold up the sessions, or the other way around.
    private func askForNews() {
        if asking == nil, wantedUsage != known.usage.revision {
            asking = Task { [weak self] in
                guard let self else { return }
                defer { asking = nil }
                while wantedUsage != known.usage.revision {
                    let wanted = wantedUsage
                    guard let next = await news("/usage", after: known.usage) else { return }
                    known.usage = next
                    knownDidChange()
                    // The answer may already be newer than what was asked for.
                    if wanted == wantedUsage { return }
                }
            }
        }
        if askingSessions == nil, let wantedSessions, wantedSessions != known.sessions.revision {
            askingSessions = Task { [weak self] in
                guard let self else { return }
                defer { askingSessions = nil }
                while let wanted = self.wantedSessions, wanted != known.sessions.revision {
                    guard let next = await news("/sessions", after: known.sessions) else { return }
                    known.sessions = next
                    knownDidChange()
                    if wanted == self.wantedSessions { return }
                }
            }
        }
    }

    /// `known` with everything that is new. Nil when nobody needs it any more.
    private func news<Part>(_ path: String, after known: OtherMacsDays<Part>) async -> OtherMacsDays<Part>? {
        var next = known
        var failures = 0
        while !Task.isCancelled, !isOver {
            let answer = try? await send("GET", "\(path)?after=\(next.revision)", timeout: timing.report)
            guard !Task.isCancelled, !isOver else { return nil }
            guard answer?.status == 200,
                  let news = (answer?.body).flatMap({ try? JSONDecoder().decode(LinkDaysNews<Part>.self, from: $0) })
            else {
                if let answer, answer.status == 200 || (400..<500).contains(answer.status) {
                    // Anything else says nothing about the connection, which the other news keep.
                    if [MacCode.notPaired, MacCode.macsOff, MacCode.moved].contains(MacAPI.Refusal(answer.body)?.code) { refused(answer) }
                    guard !isOver else { return nil }
                    log("\(path) can't be read (\(answer.status))")
                    await nap(timing.look)
                } else {
                    failures += 1
                    await nap(timing.retry(failures))
                }
                continue
            }
            failures = 0
            next.take(news)
            if news.isLast { return next }
        }
        return nil
    }

    /// Nothing runs before the main Mac has agreed, which it does once and in time.
    private func begin(_ waiting: LinkWaiting) async {
        guard !isOver, waiting.kind != nil else { return }
        beginning.insert(waiting.id)
        defer { beginning.remove(waiting.id) }
        var answer: (status: Int, body: Data)?
        for attempt in 0..<3 where answer == nil && !Task.isCancelled {
            if attempt > 0 { await nap(timing.retry(1)) }
            guard !isOver else { return }
            answer = try? await send("POST", "/requests/\(waiting.id)", body: MacAPI.Progress.started, timeout: timing.request)
            if answer?.status == 408 { answer = nil }
        }
        guard answer?.status == 200, !Task.isCancelled, !isOver,
              let request = waiting.request(expiresAt: Int(Date().timeIntervalSince1970) + timing.begin)
        else { return log("a request was not approved") }
        approved.insert(waiting.id)
        onRequest(request)
    }

    // MARK: Requests

    private func refused(_ answer: (status: Int, body: Data)) {
        let refusal = MacAPI.Refusal(answer.body)
        if refusal?.code == MacCode.moved, let hub = refusal?.hub, MainMacInvitation("\(hub.origin)/#x") != nil {
            guard !isOver else { return }
            update(.moved)
            return onMoved(MainMac(origin: hub.origin, id: hub.id, name: hub.name, token: main.token))
        }
        let next: Status = switch refusal?.code {
        case MacCode.notPaired: .removed
        case MacCode.macsOff: .off
        // An API of another version is at another path.
        case MacCode.otherVersion, MacCode.unknownPath, MacCode.methodNotAllowed: .otherVersion
        default: .unreachable
        }
        // One report that isn't accepted says nothing about the connection.
        if next == .unreachable, [400, 408, 413].contains(answer.status) { return log("a report was refused (\(answer.status))") }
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
