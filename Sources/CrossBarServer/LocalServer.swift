import CrossBarMessages
import Foundation

/// Why the server can't run.
public enum ServerFailure: Error, Equatable, Sendable {
    case newerDatabase
    case unreadableData(String)
    /// Another server, perhaps of an earlier version, uses the history.
    case locked
    /// The files of the phone page are missing.
    case missingPage
    case cannotListen(String)

    /// For the log.
    fileprivate var line: String {
        switch self {
        case .newerDatabase: "the database is from a newer version"
        case .unreadableData(let reason): reason
        case .locked: "another server uses the data folder"
        case .missingPage: "the files of the phone page are missing"
        case .cannotListen(let reason): "can't listen: \(reason)"
        }
    }
}

/// How long things may take and how many connections there are. Tests shorten them.
struct ServerTiming: Sendable {
    var connections = 32
    /// For the headers of a request.
    var headersWithin = Duration.seconds(10)
    /// No body gets longer than this, whatever its own limit says.
    var longestBodyWait = Duration.seconds(MacTiming.report)
    /// For the rest of a refused body.
    var discardWithin = Duration.seconds(1)
    /// For a whole connection, so that one that never reads its answer doesn't keep its place.
    var connectionEndsAfter = Duration.seconds(120)
    /// How long a Mac's request for news waits for some.
    var newsWithin = Duration.seconds(MacTiming.news)
    /// Seconds since a Mac last asked for news. Allow more than newsWithin for the next request to arrive.
    var macOnlineFor = MacTiming.online
    var watchEvery = Duration.seconds(5)
    var codeCheckEvery = Duration.seconds(1)
    /// How long the lock may stay with a server that is just ending.
    var lockTries = 50
    var lockPause = Duration.milliseconds(100)
}

/// The server of this Mac, in this process: the history, and HTTP on 127.0.0.1 while phones or Macs can connect.
public actor LocalServer {
    private enum Phase { case new, starting, running, stopping, stopped }

    /// What the server says, for one reader. It ends after `stop`.
    public nonisolated let events: AsyncStream<LinkEvent>
    private let eventsOut: AsyncStream<LinkEvent>.Continuation
    private typealias Command = @Sendable (ServerState?, Int) -> Void
    private nonisolated let inbox: AsyncStream<Command>.Continuation
    private let messages: AsyncStream<Command>
    /// SQLite blocks, so the server has a thread of its own and takes none from the others.
    private nonisolated let queue = DispatchSerialQueue(label: "CrossBarServer")
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let dataFolder: URL
    private let page: URL?
    private let usesPlaceholders: Bool
    private let timing: ServerTiming
    private let log: @Sendable (String) -> Void

    private var phase = Phase.new
    /// Set by a `stop` while `start` runs.
    private var isStopWanted = false
    private var stopWaiters: [CheckedContinuation<Void, Never>] = []
    private var state: ServerState?
    private var listener: HTTPListener?
    private var lock: Int32?
    /// Keeps App Nap from slowing the app down while others can ask it something. The Mac may still sleep.
    private var activity: (any NSObjectProtocol)?
    private var reader: Task<Void, Never>?
    private var watch: Task<Void, Never>?
    private var codeClock: Task<Void, Never>?
    /// The requests for news that wait for a change.
    private var newsWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    /// `page` is the folder of the built phone page.
    public init(dataFolder: URL, page: URL?, log: @escaping @Sendable (String) -> Void) {
        self.init(dataFolder: dataFolder, page: page, usesPlaceholders: false, timing: ServerTiming(), log: log)
    }

    /// For work on the page: without its files, placeholders are served.
    package init(dataFolder: URL, pageOrPlaceholders page: URL?, log: @escaping @Sendable (String) -> Void) {
        self.init(dataFolder: dataFolder, page: page, usesPlaceholders: true, timing: ServerTiming(), log: log)
    }

    init(dataFolder: URL, page: URL?, usesPlaceholders: Bool, timing: ServerTiming, log: @escaping @Sendable (String) -> Void) {
        self.dataFolder = dataFolder
        self.page = page
        self.usesPlaceholders = usesPlaceholders
        self.timing = timing
        self.log = log
        (events, eventsOut) = AsyncStream.makeStream()
        (messages, inbox) = AsyncStream.makeStream()
    }

    /// Opens the history and listens. The first event is `ready`. Call it once.
    public func start(_ hello: LinkHello) async throws(ServerFailure) {
        guard phase == .new else { return }
        phase = .starting
        log("version \(hello.appVersion), protocol \(LinkProtocol.version)")
        do {
            try await open(hello)
        } catch {
            log(error.line)
            await shutDown()
            throw error
        }
        guard !isStopWanted else { return await shutDown() }
        phase = .running
        run(macs: hello.macs)
    }

    /// Messages are handled in the order they are sent, after `start`.
    public nonisolated func send(_ message: LinkMessage) {
        inbox.yield { state, now in state?.receive(message, now: now) }
    }

    public func beginTakingOver(id: String, name: String) async throws -> String {
        try await perform { try $0.beginTakingOver(id: id, name: name, now: $1) }
    }

    public func takePage(_ page: Data, firstFrom hub: String?) async throws {
        try await perform { state, _ in try state.takePage(page, firstFrom: hub) }
    }

    public func stopTakingOver() async throws {
        try await perform { state, _ in try state.stopTakingOver() }
    }

    private func perform<Value: Sendable>(_ action: @escaping @Sendable (ServerState, Int) throws -> Value) async throws -> Value {
        guard running != nil else { throw Failure.starting }
        return try await withCheckedThrowingContinuation { reply in
            inbox.yield { state, now in
                guard let state else { return reply.resume(throwing: Failure.starting) }
                state.requests.settle(now: now)
                do {
                    let value = try action(state, now)
                    state.tellMacs(now: now)
                    reply.resume(returning: value)
                } catch {
                    if error is SQLiteError { state.logDatabase(error) }
                    reply.resume(throwing: error)
                }
            }
        }
    }

    /// Closes every connection and the history and gives back the lock before it returns.
    public func stop() async {
        switch phase {
        case .new: await shutDown()
        case .running: await shutDown()
        case .starting:
            isStopWanted = true
            await stopped()
        case .stopping: await stopped()
        case .stopped: break
        }
    }

    private func stopped() async {
        await withCheckedContinuation { stopWaiters.append($0) }
    }

    /// Returns early, without an error, when a `stop` comes in between.
    private func open(_ hello: LinkHello) async throws(ServerFailure) {
        do { try DataFolder.prepare(dataFolder) } catch { throw Self.unusable(error) }
        guard try await takeLock() else { return }
        let database: Database
        do {
            database = try Database(folder: dataFolder, log: log)
        } catch {
            switch error {
            case .newer: throw .newerDatabase
            case .unreadable(let reason): throw .unreadableData("can't open the database: \(reason)")
            }
        }
        var files = PageFiles.placeholder
        if let built = page.flatMap({ PageFiles(folder: $0) }) {
            files = built
        } else if hello.phone, !usesPlaceholders {
            throw .missingPage
        }
        if hello.phone || hello.macs {
            do {
                listener = try await HTTPListener.open(server: self, timing: timing)
            } catch {
                throw .cannotListen(HTTPListener.reason(error))
            }
        }
        guard !isStopWanted else { return }
        let state = ServerState(
            database: database, macID: hello.macID, name: LinkOwnName(name: hello.macName, namedAt: hello.namedAt),
            port: listener?.port, servesPhones: hello.phone, servesMacs: hello.macs,
            macOnlineFor: timing.macOnlineFor, page: files, log: log)
        do {
            try state.greet(hello, now: Self.now())
        } catch {
            let reason = (error as? SQLiteError)?.description ?? "unexpected error"
            throw .unreadableData("can't open the database: \(reason)")
        }
        self.state = state
    }

    private static func unusable(_ error: FileError) -> ServerFailure { .unreadableData("can't use the data folder: \(error)") }

    /// False when a `stop` came while it waited.
    private func takeLock() async throws(ServerFailure) -> Bool {
        for left in (0..<timing.lockTries).reversed() {
            if isStopWanted { return false }
            do {
                lock = try DataFolder.lock(dataFolder)
            } catch {
                throw Self.unusable(error)
            }
            if lock != nil { return true }
            if left > 0 { try? await Task.sleep(for: timing.lockPause) }
        }
        throw .locked
    }

    private func run(macs: Bool) {
        if listener != nil {
            log("listening on this Mac")
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: "Answering phones and other Macs")
        }
        publish()
        watchCode()
        reader = Task {
            for await command in messages {
                command(running, Self.now())
                if running != nil { changed() }
            }
        }
        guard macs else { return }
        watch = Task {
            while (try? await Task.sleep(for: timing.watchEvery)) != nil { watchMacs() }
        }
    }

    private func shutDown() async {
        phase = .stopping
        inbox.finish()
        // Drain queued calls so their callers also learn that the server stopped.
        await reader?.value
        reader = nil
        watch?.cancel()
        codeClock?.cancel()
        watch = nil
        codeClock = nil
        wakeNews()
        await listener?.close()
        listener = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        // Closes the database, before another server can get the lock.
        state = nil
        if let lock { close(lock) }
        lock = nil
        eventsOut.finish()
        phase = .stopped
        for waiter in stopWaiters { waiter.resume() }
        stopWaiters = []
    }

    private static func now() -> Int { Int(Date().timeIntervalSince1970) }

    /// The state while requests and messages are handled.
    private var running: ServerState? { phase == .running ? state : nil }

    private func publish() {
        guard let state else { return }
        for event in state.events { eventsOut.yield(event) }
        state.events = []
    }

    /// After a message, a request or a timer: the app and the waiting Macs may have something to learn.
    private func changed() {
        publish()
        watchCode()
        wakeNews()
    }

    /// Notices Macs that went away and requests that nobody started.
    private func watchMacs() {
        guard let running else { return }
        let now = Self.now()
        running.requests.settle(now: now)
        running.settleMove(now: now)
        running.tellMacs(now: now)
        changed()
    }

    /// Tells the app when a code expires. Looks at the clock every second, which also counts while the Mac sleeps.
    private func watchCode() {
        guard codeClock == nil, running?.codes.isActive == true else { return }
        codeClock = Task {
            while (try? await Task.sleep(for: self.timing.codeCheckEvery)) != nil, let running = self.running, running.codes.isActive {
                running.expireCode(now: Self.now())
                self.publish()
            }
            if !Task.isCancelled { self.codeClock = nil }
        }
    }

    // MARK: Requests

    /// Nil once the server stops, like the answers below.
    func bodyLimit(_ head: RequestHead) -> Result<BodyLimit, Failure>? {
        guard let running else { return nil }
        do {
            return .success(try running.bodyLimit(head))
        } catch let failure as Failure {
            return .failure(failure)
        } catch {
            running.logDatabase(error)
            return .failure(.internalError)
        }
    }

    func respond(_ head: RequestHead, body: Data) -> Reply? {
        guard let running else { return nil }
        let reply = running.respond(head, body: body, now: Self.now())
        changed()
        return reply
    }

    /// Answers a Mac as soon as there is something it doesn't know. Cancel the task when the Mac goes away.
    func news(_ head: RequestHead) async -> Reply? {
        let until = ContinuousClock.now + timing.newsWithin
        var isFirst = true
        while let running, !Task.isCancelled {
            let now = Self.now()
            if isFirst { running.noteWaiting(head, now: now) }
            let reply = running.respond(head, body: Data(), now: now)
            publish()
            watchCode()
            if isFirst {
                // The others learn that it is there.
                isFirst = false
                wakeNews()
            }
            if reply.status != Reply.nothingNew.status || ContinuousClock.now >= until { return reply }
            // Nothing can change between the look above and the start of the wait, both being on this actor.
            await change(until: until)
        }
        return nil
    }

    private func change(until: ContinuousClock.Instant) async {
        let id = UUID()
        let timer = Task {
            if (try? await Task.sleep(until: until, clock: .continuous)) != nil { self.wakeNews(id) }
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                if Task.isCancelled { waiter.resume() } else { newsWaiters[id] = waiter }
            }
        } onCancel: {
            Task { await self.wakeNews(id) }
        }
        timer.cancel()
    }

    private func wakeNews(_ id: UUID) { newsWaiters.removeValue(forKey: id)?.resume() }

    private func wakeNews() {
        let waiting = newsWaiters.values
        newsWaiters = [:]
        for waiter in waiting { waiter.resume() }
    }
}
