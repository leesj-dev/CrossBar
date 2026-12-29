import Foundation

public enum UsageEngineError: Error, Equatable, LocalizedError {
    case notFound
    case failed(String)
    case unreadable

    public var errorDescription: String? {
        switch self {
        case .notFound: "The usage engine is missing. Build it with script/build_engine.sh."
        case .failed(let message): "The usage engine failed: \(message)"
        case .unreadable: "The usage engine's output could not be read."
        }
    }
}

/// Runs `crossbar-engine` (see engine/README.md), which reads and prices the local history.
public struct UsageEngine: Sendable {
    static let executableName = "crossbar-engine"

    /// Long, because the first run reads the whole history, and starts over when it is stopped.
    var timeout: Duration = .seconds(900)
    let executable: URL?
    /// Holds the engine's parse and price caches.
    let cacheDirectory: URL
    /// Prices with cached rates only.
    let offline: Bool
    /// A home other than the user's own.
    let home: URL?

    public init(executable: URL?, cacheDirectory: URL, offline: Bool = false, home: URL? = nil) {
        self.executable = executable
        self.cacheDirectory = cacheDirectory
        self.offline = offline
        self.home = home
    }

    /// The engine beside this program, in its app's Helpers folder, or in the checkout it was built from.
    public static func standard(
        offline: Bool = false,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> UsageEngine {
        UsageEngine(
            executable: locate(environment: environment, program: Bundle.main.executableURL),
            cacheDirectory: environment["TOKSCALE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
                ?? home.appendingPathComponent("Library/Application Support/CrossBar/engine", isDirectory: true),
            offline: offline,
            // Naming a home makes the engine ignore CLAUDE_CONFIG_DIR and the like.
            home: home.path == FileManager.default.homeDirectoryForCurrentUser.path ? nil : home)
    }

    static func locate(environment: [String: String], program: URL?) -> URL? {
        var candidates: [URL] = []
        if let path = environment["CROSSBAR_ENGINE"], !path.isEmpty { candidates.append(URL(fileURLWithPath: path)) }
        if let folder = program?.resolvingSymlinksInPath().deletingLastPathComponent() {
            candidates.append(folder.appendingPathComponent(executableName))
            candidates.append(folder.deletingLastPathComponent().appendingPathComponent("Helpers/\(executableName)"))
            var parent = folder
            while parent.path != "/" {
                candidates.append(parent.appendingPathComponent("engine/target/release/\(executableName)"))
                parent.deleteLastPathComponent()
            }
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    func run<T: Sendable>(_ decode: @Sendable (Data) async throws -> T) async throws -> T {
        guard let executable else { throw UsageEngineError.notFound }
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = executable
        process.arguments = (offline ? ["--offline"] : []) + (home.map { ["--home", $0.path] } ?? [])
        var environment = ProcessInfo.processInfo.environment
        environment["TOKSCALE_CONFIG_DIR"] = cacheDirectory.path
        process.environment = environment
        process.standardInput = FileHandle.nullDevice

        // Files rather than pipes: the output is many MB and nothing has to drain it while the engine runs.
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("crossbar-engine-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: temporary, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temporary) }
        let outputURL = temporary.appendingPathComponent("out.json")
        let errorURL = temporary.appendingPathComponent("err.txt")
        for url in [outputURL, errorURL] { FileManager.default.createFile(atPath: url.path, contents: nil) }
        let output = try FileHandle(forWritingTo: outputURL)
        let errors = try FileHandle(forWritingTo: errorURL)
        process.standardOutput = output
        process.standardError = errors

        let running = RunningProcess(process)
        let deadline = Task {
            // The time that the Mac sleeps doesn't count.
            try await Task.sleep(for: timeout, clock: .suspending)
            running.stop(timedOut: true)
        }
        defer { deadline.cancel() }
        try await withTaskCancellationHandler {
            try await running.waitUntilExit()
        } onCancel: {
            running.stop(timedOut: false)
        }
        try? output.close()
        try? errors.close()
        try Task.checkCancellation()
        if running.timedOut { throw UsageEngineError.failed("Timed out.") }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            let text = (try? String(contentsOf: errorURL, encoding: .utf8)) ?? ""
            let last = text.split(separator: "\n").last.map(String.init) ?? "status \(process.terminationStatus)"
            throw UsageEngineError.failed(String(last.prefix(300)))
        }
        return try await decode(Data(contentsOf: outputURL, options: .mappedIfSafe))
    }
}

extension UsageEngine {
    static let schema = Data("CBUSAGE3".utf8)

    struct RawEvent {
        var harness: Harness?
        var model: String
        var modelIndex: UInt32
        var sessionIndex: UInt32
        var session: String
        var timestamp: Int64
        var input: Int
        var output: Int
        var cacheRead: Int
        var cacheWrite: Int
        var cost: Double?
    }

    /// Streams the format `write` in engine/src/main.rs documents without allocating an event array or
    /// hex-encoding event IDs when `includeID` is false.
    static func stream(
        _ data: Data,
        includeID: Bool,
        _ visit: (RawEvent, () throws -> String) throws -> Void
    ) throws -> Int {
        try data.withUnsafeBytes { bytes in
            var reader = EngineReader(bytes: bytes)
            guard try Data(reader.take(Self.schema.count)) == Self.schema else { throw UsageEngineError.unreadable }
            var skipped = try reader.count()
            let stringCount = try reader.integer(UInt32.self)
            var strings: [String] = []
            strings.reserveCapacity(Int(stringCount))
            for _ in 0..<stringCount {
                strings.append(String(decoding: try reader.take(Int(reader.integer(UInt32.self))), as: UTF8.self))
            }
            let harnesses = strings.map(Harness.init(rawValue:))
            func index(_ value: UInt32) throws -> Int {
                guard value < strings.count else { throw UsageEngineError.unreadable }
                return Int(value)
            }
            let total = try Int(reader.integer(UInt32.self))
            for _ in 0..<total {
                let idBytes = try reader.take(32)
                let harness = try harnesses[index(reader.integer())]
                let modelIdx = try reader.integer(UInt32.self)
                let model = try strings[index(modelIdx)]
                let sessionIdx = try reader.integer(UInt32.self)
                let session = try strings[index(sessionIdx)]
                let timestamp = try reader.integer(Int64.self)
                let (input, output) = try (reader.count(), reader.count())
                let (cacheRead, cacheWrite) = try (reader.count(), reader.count())
                let cost = Double(bitPattern: try reader.integer())
                let counts = UsagePart.validCount
                guard timestamp > 0, timestamp < Int64(UsagePart.validStart.upperBound) * 1000,
                      counts.contains(input), counts.contains(output), counts.contains(cacheRead), counts.contains(cacheWrite) else {
                    if skipped < Int.max { skipped += 1 }
                    continue
                }
                let event = RawEvent(
                    harness: harness,
                    model: model,
                    modelIndex: modelIdx,
                    sessionIndex: sessionIdx,
                    session: session,
                    timestamp: timestamp,
                    input: input,
                    output: output,
                    cacheRead: cacheRead,
                    cacheWrite: cacheWrite,
                    cost: cost.isNaN ? nil : cost
                )
                try visit(event) {
                    includeID ? EngineReader.hex(idBytes) : ""
                }
            }
            guard reader.isAtEnd else { throw UsageEngineError.unreadable }
            return skipped
        }
    }
}

private struct EngineReader {
    let bytes: UnsafeRawBufferPointer
    private var offset = 0

    init(bytes: UnsafeRawBufferPointer) { self.bytes = bytes }

    var isAtEnd: Bool { offset == bytes.count }

    mutating func take(_ length: Int) throws -> UnsafeRawBufferPointer {
        guard length <= bytes.count - offset else { throw UsageEngineError.unreadable }
        defer { offset += length }
        return UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + length])
    }

    mutating func integer<T: FixedWidthInteger & BitwiseCopyable>(_: T.Type = T.self) throws -> T {
        T(littleEndian: try take(MemoryLayout<T>.size).loadUnaligned(as: T.self))
    }

    mutating func count() throws -> Int {
        Int(clamping: try integer(UInt64.self))
    }

    static func hex(_ source: UnsafeRawBufferPointer) -> String {
        String(unsafeUninitializedCapacity: source.count * 2) { text in
            for (index, byte) in source.enumerated() {
                text[index * 2] = Self.digit(byte >> 4)
                text[index * 2 + 1] = Self.digit(byte & 15)
            }
            return source.count * 2
        }
    }

    private static func digit(_ value: UInt8) -> UInt8 { value < 10 ? 48 + value : 87 + value }
}

/// Starts a process once and lets cancellation end it, whichever comes first.
private final class RunningProcess: @unchecked Sendable {
    private let process: Process
    private let lock = NSLock()
    private var started = false
    private var cancelled = false
    private var expired = false

    var timedOut: Bool { lock.withLock { expired } }

    init(_ process: Process) { self.process = process }

    func waitUntilExit() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lock.withLock {
                if cancelled { return continuation.resume() }
                process.terminationHandler = { _ in continuation.resume() }
                do {
                    try process.run()
                    started = true
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func stop(timedOut: Bool) {
        lock.withLock {
            guard !cancelled, !started || process.isRunning else { return }
            cancelled = true
            expired = timedOut
            guard started else { return }
            kill(process.processIdentifier, SIGTERM)
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [process] in
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
        }
    }
}
