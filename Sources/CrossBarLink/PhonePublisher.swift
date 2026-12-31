import Foundation

/// Where phones find the page, or why they can't.
public enum PhoneAddress: Equatable, Sendable {
    case notInstalled
    case off
    case signedOut
    case awaitingApproval
    case connecting
    /// MagicDNS or HTTPS certificates are off.
    case needsHTTPS
    /// Something else uses the port the phones know.
    case portTaken
    case failed
    /// The page can be opened at this origin.
    case working(String)
}

/// Publishes the server's page to the user's Tailscale network while the server runs.
@MainActor
public final class PhonePublisher {
    public struct Timing: Sendable {
        /// Between looks while something is in the way that only the user can change.
        var look: Duration = .seconds(60)
        /// Between looks while Tailscale is starting.
        var starting: Duration = .seconds(5)
        /// How long the address gets to appear.
        var appear: Duration = .seconds(10)
        var poll: Duration = .milliseconds(300)
        /// How long an earlier command gets to give its port back.
        var release: Duration = .seconds(5)
        var steady: Duration = .seconds(60)
        var retries = LinkServer.Timing().retries

        public init() {}
    }

    public private(set) var address = PhoneAddress.connecting
    /// The Tailscale login of this Mac's user, known once the address works.
    public private(set) var owner: String?
    public var didChange: () -> Void = {}
    /// The port the phones know. Kept by the owner.
    public var savedPort: () -> Int? = { nil }
    public var savePort: (Int?) -> Void = { _ in }

    private let commands: any TailscaleCommands
    private let timing: Timing
    private let log: @Sendable (String) -> Void
    private var loop: Task<Void, Never>?
    private var command: (any ProgramRun)?
    /// The wait that is under way, which `look` ends.
    private var nap: Task<Void, Never>?
    private var isWoken = false

    public convenience init(tailscale: Tailscale, log: @escaping @Sendable (String) -> Void) {
        self.init(commands: tailscale, log: log)
    }

    init(commands: any TailscaleCommands, timing: Timing = Timing(), log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.commands = commands
        self.timing = timing
        self.log = log
    }

    // MARK: Control

    /// Publishes the server that listens on `port` of this Mac, in place of an earlier one.
    public func publish(port: Int) {
        replaceLoop { await $0.keepPublishing("http://127.0.0.1:\(port)") }
    }

    public func stop() {
        replaceLoop { _ in }
    }

    /// For quitting: closes the pipe, which ends the command, and waits for nothing.
    public func closeNow() {
        loop?.cancel()
        command?.closeInput()
    }

    /// Something may have changed: looks again now rather than later.
    public func look() {
        isWoken = true
        nap?.cancel()
    }

    public func tryAgain() {
        update(.connecting)
        look()
    }

    /// Gives up the port that is taken. The phones have to be told the new address.
    public func useAnotherPort() {
        savePort(nil)
        tryAgain()
    }

    private func replaceLoop(_ body: @escaping @MainActor (PhonePublisher) async -> Void) {
        let previous = loop
        previous?.cancel()
        update(.connecting)
        loop = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self else { return }
            await body(self)
        }
    }

    private func update(_ next: PhoneAddress) {
        guard next != address else { return }
        address = next
        didChange()
    }

    /// Ends early when it is woken.
    private func rest(_ time: Duration) async {
        if !isWoken {
            let nap = Task { _ = try? await Task.sleep(for: time) }
            self.nap = nap
            await withTaskCancellationHandler { await nap.value } onCancel: { nap.cancel() }
            self.nap = nil
        }
        isWoken = false
    }

    // MARK: Publishing

    private func keepPublishing(_ target: String) async {
        var failures = 0
        while !Task.isCancelled {
            guard let program = commands.find() else {
                update(.notInstalled)
                await rest(timing.look)
                continue
            }
            let status = await commands.status(program)
            guard !Task.isCancelled else { return }
            if let obstacle = status.map(\.obstacle) ?? .off {
                update(obstacle)
                await rest(obstacle == .connecting ? timing.starting : timing.look)
                continue
            }
            guard let host = status?.host else { continue }
            owner = status?.login
            let port: Int
            switch await freePort(program) {
            case .success(let free): port = free
            case .failure(let reason):
                guard !Task.isCancelled else { return }
                update(reason.address)
                await rest(timing.look)
                continue
            }
            guard !Task.isCancelled else { return }
            let wasSteady = await serve(program, host: host, port: port, target: target)
            guard !Task.isCancelled else { return }
            failures = wasSteady ? 1 : failures + 1
            await rest(timing.retries[min(failures, timing.retries.count) - 1])
        }
    }

    private struct Obstacle: Error { var address: PhoneAddress }

    private func freePort(_ program: URL) async -> Result<Int, Obstacle> {
        let deadline = ContinuousClock.now + timing.release
        while !Task.isCancelled {
            guard let services = await commands.services(program) else { break }
            if let port = services.port(saved: savedPort()) { return .success(port) }
            // It can still belong to the command that ended just now.
            guard ContinuousClock.now < deadline else { return .failure(Obstacle(address: .portTaken)) }
            try? await Task.sleep(for: timing.poll)
        }
        return .failure(Obstacle(address: .failed))
    }

    /// Returns when the address no longer works or publishing was stopped, and whether it had worked for a while.
    private func serve(_ program: URL, host: String, port: Int, target: String) async -> Bool {
        guard let run = try? commands.serve(program, port: port, target: target) else {
            update(.failed)
            return false
        }
        command = run
        let watch = Task { [weak self] in
            for await _ in run.events {}
            if !Task.isCancelled { self?.look() }
        }
        let isPublished = { [commands] in
            await commands.services(program)?.leads(from: host, port: port, to: target)
        }
        var since: ContinuousClock.Instant?
        let deadline = ContinuousClock.now + timing.appear
        while !Task.isCancelled, !run.hasEnded, ContinuousClock.now < deadline {
            if await isPublished() == true {
                since = .now
                break
            }
            try? await Task.sleep(for: timing.poll)
        }
        if since != nil, !Task.isCancelled, !run.hasEnded {
            savePort(port)
            log("the phone page is published")
            update(.working("https://\(host):\(port)"))
            isWoken = false
            while !Task.isCancelled, !run.hasEnded {
                // Only its end, a look or a stop ends this.
                await rest(.seconds(86_400))
                guard !Task.isCancelled, !run.hasEnded else { break }
                if await isPublished() == false { break }
            }
            if !Task.isCancelled {
                log("the phone page is no longer published")
                update(.connecting)
            }
        } else if !Task.isCancelled {
            log("the phone page could not be published")
            update(.failed)
        }
        run.closeInput()
        // It ends by itself, because a signal would only reach its shell. Its own task, because sleeping ends at
        // once in a cancelled one.
        _ = await Task { [timing] in await run.hasEnded(within: timing.release) }.value
        watch.cancel()
        command = nil
        isWoken = false
        return since.map { .now - $0 >= timing.steady } ?? false
    }
}
