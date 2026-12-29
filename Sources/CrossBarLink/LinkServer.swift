import CrossBarServer
import Foundation

/// Keeps this Mac's server running while it is wanted, and passes messages both ways.
@MainActor
public final class LinkServer {
    /// Why the server doesn't run, as Settings explains it.
    public enum Problem: Equatable, Sendable {
        /// It couldn't start three times in a row. It is tried again.
        case keepsEnding
        case newerDatabase
        case unreadableData
        /// The files of the phone page are missing.
        case damaged
    }

    public struct Timing: Sendable {
        /// The waits before it is started again. The last one repeats.
        var retries: [Duration] = [1, 2, 4, 8, 16, 30, 60].map { .seconds($0) }

        public init() {}

        func retry(_ failures: Int) -> Duration { retries[min(failures, retries.count) - 1] }
    }

    /// Set once the server is ready, until it ends.
    public private(set) var ready: LinkReady?
    public private(set) var problem: Problem?
    /// Called when `ready` or `problem` changed.
    public var didChange: () -> Void = {}
    public var onEvent: (LinkEvent) -> Void = { _ in }

    private let timing: Timing
    private let log: @Sendable (String) -> Void
    private let make: @Sendable () -> any ServerRun
    private let pause: @Sendable (Duration) async -> Void
    private var loop: Task<Void, Never>?
    private var current: (any ServerRun)?

    public convenience init(folders: ServerFolders, log: @escaping @Sendable (String) -> Void) {
        self.init(log: log, make: {
            // The page is looked up at every start, because an update replaces the app.
            LocalServer(
                dataFolder: folders.dataFolder,
                page: ServerFolders.page(resources: Bundle.main.resourceURL, program: Bundle.main.executableURL),
                log: { log(String($0.prefix(500))) })
        })
    }

    /// `make` gives a new server for every start.
    init(
        timing: Timing = Timing(), log: @escaping @Sendable (String) -> Void = { _ in },
        make: @escaping @Sendable () -> any ServerRun,
        pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.timing = timing
        self.log = log
        self.make = make
        self.pause = pause
    }

    // MARK: Running

    /// Starts the server, or starts it over, after the one before has stopped.
    public func run(_ hello: LinkHello) {
        replaceLoop { await $0.keepRunning(hello) }
    }

    public func stop() {
        replaceLoop { _ in }
    }

    /// For quitting: returns at once. What the server holds, the system takes back when the app ends.
    public func closeNow() {
        loop?.cancel()
        current = nil
    }

    /// Dropped unless the server is ready: everything is sent again once it is.
    public func send(_ message: LinkMessage) {
        guard ready != nil else { return }
        current?.send(message)
    }

    private func running() throws -> any ServerRun {
        guard ready != nil, let current else { throw MainMacError("CrossBar couldn't start the hub on that Mac.") }
        return current
    }

    public func beginTakingOver(id: String, name: String) async throws -> String {
        try await running().beginTakingOver(id: id, name: name)
    }

    public func takePage(_ page: Data, firstFrom hub: String?) async throws {
        try await running().takePage(page, firstFrom: hub)
    }

    public func stopTakingOver() async throws {
        try await running().stopTakingOver()
    }

    private func replaceLoop(_ body: @escaping @MainActor (LinkServer) async -> Void) {
        let previous = loop
        previous?.cancel()
        loop = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self else { return }
            update(ready: nil, problem: nil)
            await body(self)
        }
    }

    private func update(ready: LinkReady?, problem: Problem?) {
        guard ready != self.ready || problem != self.problem else { return }
        self.ready = ready
        self.problem = problem
        didChange()
    }

    private func keepRunning(_ hello: LinkHello) async {
        var failures = 0
        while !Task.isCancelled {
            let server = make()
            do throws(ServerFailure) {
                try await server.start(hello)
                if !Task.isCancelled {
                    failures = 0
                    await listen(to: server)
                }
                await end(server)
                guard !Task.isCancelled else { break }
                log("the server ended")
            } catch {
                await end(server)
                guard !Task.isCancelled else { break }
                log(String("the server could not start: \(error)".prefix(500)))
                switch error {
                case .newerDatabase: return update(ready: nil, problem: .newerDatabase)
                case .unreadableData: return update(ready: nil, problem: .unreadableData)
                case .missingPage: return update(ready: nil, problem: .damaged)
                case .locked, .cannotListen: break
                }
            }
            failures += 1
            update(ready: nil, problem: failures >= 3 ? .keepsEnding : nil)
            await pause(timing.retry(failures))
        }
        update(ready: nil, problem: nil)
    }

    /// Passes on what a started server says, until it ends or this is cancelled.
    private func listen(to server: any ServerRun) async {
        current = server
        for await event in server.events {
            guard !Task.isCancelled else { break }
            if case .ready(let ready) = event { update(ready: ready, problem: nil) }
            onEvent(event)
        }
        current = nil
    }

    /// In a task of its own, so that a cancelled one doesn't cut the stopping short.
    private func end(_ server: any ServerRun) async {
        await Task { await server.stop() }.value
    }
}
