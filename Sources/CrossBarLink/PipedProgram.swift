import Foundation

/// What a program CrossBar started reports. `ended` comes last.
enum ProgramEvent: Equatable, Sendable {
    /// A line of its output, without the end.
    case line(Data)
    /// A line of what it writes for the log.
    case log(String)
    /// Its exit code, or the number of the signal that ended it as a negative number.
    case ended(Int32)
}

/// A running program that ends when its input does. Tests have their own.
protocol ProgramRun: Sendable {
    /// For one reader.
    var events: AsyncStream<ProgramEvent> { get }
    func send(_ line: Data)
    /// Closes its input and returns at once.
    func closeInput()
    /// Asks it to end, and then makes it.
    func terminate()
    func kill()
    var hasEnded: Bool { get }
}

extension ProgramRun {
    func hasEnded(within limit: Duration) async -> Bool {
        let deadline = ContinuousClock.now + limit
        while !hasEnded, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        return hasEnded
    }
}

/// A program that reads from a pipe the app holds. When the app ends, however it ends, the system closes the pipe,
/// and so the program ends too.
final class PipedProgram: ProgramRun, @unchecked Sendable {
    let events: AsyncStream<ProgramEvent>

    private let process = Process()
    private let input = Pipe()
    /// Writing waits for a program that is slow to read, so it stays off the callers' threads. Everything about the
    /// pipe happens here.
    private let writing = DispatchQueue(label: "crossbar.link.write")
    private var isClosed = false

    /// `environment` is all the program gets of one. What it writes is thrown away unless `readsOutput`.
    init(_ program: URL, _ arguments: [String], environment: [String: String], readsOutput: Bool) throws {
        let (events, report) = AsyncStream.makeStream(of: ProgramEvent.self)
        self.events = events
        process.executableURL = program
        process.arguments = arguments
        process.environment = environment
        process.standardInput = input
        // Writing to a program that has died must fail rather than end the app.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        let reading = DispatchGroup()
        let pipes = readsOutput ? (output: Pipe(), log: Pipe()) : nil
        process.standardOutput = pipes?.output ?? FileHandle.nullDevice
        process.standardError = pipes?.log ?? FileHandle.nullDevice
        process.terminationHandler = { process in
            let status = process.terminationReason == .exit ? process.terminationStatus : -process.terminationStatus
            // What it wrote last still has to be read. Something it left running could keep the pipes open.
            DispatchQueue.global().async {
                _ = reading.wait(timeout: .now() + 1)
                report.yield(.ended(status))
                report.finish()
            }
        }
        if let pipes {
            Self.read(pipes.output, reading, tooLong: { report.yield(.log("left out a line that was too long")) }) { report.yield(.line($0)) }
            Self.read(pipes.log, reading, tooLong: {}) { report.yield(.log(String(decoding: $0, as: UTF8.self))) }
        }
        try process.run()
        // Only the program may hold these ends, or neither side would see the other one end.
        try? input.fileHandleForReading.close()
        try? pipes?.output.fileHandleForWriting.close()
        try? pipes?.log.fileHandleForWriting.close()
    }

    private static func read(
        _ pipe: Pipe, _ group: DispatchGroup, tooLong: @escaping @Sendable () -> Void, line: @escaping @Sendable (Data) -> Void
    ) {
        let end = pipe.fileHandleForReading
        group.enter()
        // A thread of its own, because it waits until the program ends.
        Thread.detachNewThread {
            var splitter = LineSplitter(limit: LinkProtocol.longestLineToApp)
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = Darwin.read(end.fileDescriptor, &buffer, buffer.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                let skipped = splitter.skipped
                splitter.add(Data(buffer.prefix(count))).forEach(line)
                if splitter.skipped > skipped { tooLong() }
            }
            group.leave()
        }
    }

    func send(_ line: Data) {
        writing.async { [self] in
            guard !isClosed else { return }
            // A program that has died can't be written to; its end is reported anyway.
            try? input.fileHandleForWriting.write(contentsOf: line)
        }
    }

    func closeInput() {
        writing.async { [self] in
            guard !isClosed else { return }
            isClosed = true
            try? input.fileHandleForWriting.close()
        }
    }

    var hasEnded: Bool { !process.isRunning }

    func terminate() { if process.isRunning { process.terminate() } }

    func kill() { if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) } }
}
