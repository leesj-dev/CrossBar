import Foundation

/// Keeps `crossbar-server` running while it is wanted, and passes messages both ways.
@MainActor
public final class LinkServer {
    /// Why the server doesn't run, as Settings explains it.
    public enum Problem: Equatable, Sendable {
        /// It ended three times in a row. It is tried again.
        case keepsEnding
        case newerDatabase
        case unreadableData
        /// The program is missing or speaks another protocol.
        case damaged
    }

    public struct Timing: Sendable {
        /// How long the server gets to say that it is ready.
        var ready: Duration = .seconds(10)
        /// After this long the failures before are forgotten.
        var steady: Duration = .seconds(60)
        /// The waits before it is started again. The last one repeats.
        var retries: [Duration] = [1, 2, 4, 8, 16, 30, 60].map { .seconds($0) }
        /// How long it gets to end after its input, and then after being asked to.
        var end: Duration = .seconds(2)
        var terminate: Duration = .seconds(1)

        public init() {}

        func retry(_ failures: Int) -> Duration { retries[min(failures, retries.count) - 1] }
    }

    /// Set once the server is ready, until it ends.
    public private(set) var ready: LinkReady?
    public private(set) var problem: Problem?
    /// Called when `ready` or `problem` changed.
    public var didChange: () -> Void = {}
    public var onEvent: (LinkEvent) -> Void = { _ in }

    private let program: ServerProgram
    private let timing: Timing
    private let log: @Sendable (String) -> Void
    private let start: @Sendable (URL) throws -> any ProgramRun
    private let pause: @Sendable (Duration) async -> Void
    private var loop: Task<Void, Never>?
    private var current: (any ProgramRun)?

    public convenience init(program: ServerProgram, log: @escaping @Sendable (String) -> Void) {
        self.init(program: program, log: log, start: program.run)
    }

    init(
        program: ServerProgram, timing: Timing = Timing(), log: @escaping @Sendable (String) -> Void = { _ in },
        start: @escaping @Sendable (URL) throws -> any ProgramRun,
        pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.program = program
        self.timing = timing
        self.log = log
        self.start = start
        self.pause = pause
    }

    // MARK: Running

    /// Starts the server, or starts it over, after the one before has ended.
    public func run(_ hello: LinkHello) {
        replaceLoop { await $0.keepRunning(hello) }
    }

    public func stop() {
        replaceLoop { _ in }
    }

    /// For quitting: closes the pipe, which ends the server, and waits for nothing.
    public func closeNow() {
        loop?.cancel()
        current?.closeInput()
    }

    /// Dropped unless the server is ready: everything is sent again once it is.
    public func send(_ message: LinkMessage) {
        guard ready != nil, let current else { return }
        write(message, to: current)
    }

    private func write(_ message: LinkMessage, to run: any ProgramRun) {
        do {
            let line = try message.line()
            guard line.count <= LinkProtocol.longestLineToServer else { return log("a message was too long to send") }
            run.send(line)
        } catch {
            log("a message could not be written")
        }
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
            guard let file = program.locate() else { return update(ready: nil, problem: .damaged) }
            let end = await runOnce(file, hello)
            guard !Task.isCancelled else { return update(ready: nil, problem: nil) }
            switch end.status {
            case 10: return update(ready: nil, problem: .newerDatabase)
            case 11: return update(ready: nil, problem: .unreadableData)
            case 13: return update(ready: nil, problem: .damaged)
            default: break
            }
            failures = end.wasSteady ? 1 : failures + 1
            update(ready: nil, problem: failures >= 3 ? .keepsEnding : nil)
            log("the server ended (\(end.status.map(String.init) ?? "not started")), failure \(failures)")
            await pause(timing.retry(failures))
        }
    }

    /// `status` is nil when the program could not be started.
    private func runOnce(_ file: URL, _ hello: LinkHello) async -> (status: Int32?, wasSteady: Bool) {
        let run: any ProgramRun
        do {
            run = try start(file)
        } catch {
            log("the server could not be started")
            return (nil, false)
        }
        current = run
        write(.hello(hello), to: run)
        var readyAt: ContinuousClock.Instant?
        let deadline = Task { [timing] in
            try await Task.sleep(for: timing.ready)
            log("the server wasn't ready in time")
            await Self.end(run, timing)
        }
        var status: Int32?
        for await event in run.events {
            switch event {
            case .log(let line):
                log(String(line.prefix(500)))
            case .ended(let code):
                status = code
            case .line(let line):
                guard !Task.isCancelled, let event = parse(line) else { continue }
                if case .ready(let ready) = event {
                    deadline.cancel()
                    readyAt = .now
                    update(ready: ready, problem: nil)
                }
                onEvent(event)
            }
        }
        deadline.cancel()
        // Cancelled before it ended by itself.
        if status == nil { await Self.end(run, timing) }
        current = nil
        return (status, readyAt.map { .now - $0 >= timing.steady } ?? false)
    }

    private func parse(_ line: Data) -> LinkEvent? {
        do {
            return try LinkEvent.parse(line)
        } catch {
            log("left out a line that could not be read")
            return nil
        }
    }

    /// Returns once the program has ended. Its own task, because sleeping ends at once in a cancelled one.
    private static func end(_ run: any ProgramRun, _ timing: Timing) async {
        await Task {
            run.closeInput()
            guard await !run.hasEnded(within: timing.end) else { return }
            run.terminate()
            guard await !run.hasEnded(within: timing.terminate) else { return }
            run.kill()
            _ = await run.hasEnded(within: timing.terminate)
        }.value
    }
}
