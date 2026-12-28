import Foundation
import os

/// What a program CrossBar started reports.
enum ProgramEvent: Equatable, Sendable {
    /// Its exit code, or the number of the signal that ended it as a negative number.
    case ended(Int32)
}

/// A running program that ends when its input does. Tests have their own.
protocol ProgramRun: Sendable {
    /// For one reader.
    var events: AsyncStream<ProgramEvent> { get }
    /// Closes its input and returns at once.
    func closeInput()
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
/// and so the program ends too. What it writes is thrown away.
///
/// Unchecked because of `Process`: after the start only `isRunning` is read, and the pipe is closed under a lock.
final class PipedProgram: ProgramRun, @unchecked Sendable {
    let events: AsyncStream<ProgramEvent>

    private let process = Process()
    private let input = Pipe()
    private let closing = OSAllocatedUnfairLock()

    /// `environment` is all the program gets of one.
    init(_ program: URL, _ arguments: [String], environment: [String: String]) throws {
        let (events, report) = AsyncStream.makeStream(of: ProgramEvent.self)
        self.events = events
        process.executableURL = program
        process.arguments = arguments
        process.environment = environment
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { process in
            report.yield(.ended(process.terminationReason == .exit ? process.terminationStatus : -process.terminationStatus))
            report.finish()
        }
        try process.run()
        // Only the program may hold this end, or it would never see the pipe close.
        try? input.fileHandleForReading.close()
    }

    func closeInput() {
        closing.withLock { try? input.fileHandleForWriting.close() }
    }

    var hasEnded: Bool { !process.isRunning }
}
