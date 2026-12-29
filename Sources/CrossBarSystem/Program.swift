import Foundation

private struct ProgramError: LocalizedError {
    let errorDescription: String?
}

/// Runs a program without a terminal and returns its exit status, or nil when it took longer than `limit`. A
/// program that is given up on, also because the task was cancelled, has ended when this returns. What it prints
/// is thrown away unless `output` takes it.
package func runProgram(
    _ program: URL, _ arguments: [String], environment: [String: String], folder: URL? = nil,
    output: FileHandle = .nullDevice, limit: Duration, grace: Duration, started: (Int32) -> Void = { _ in }
) async throws -> Int32? {
    try Task.checkCancellation()
    let process = Process()
    process.executableURL = program
    process.arguments = arguments
    process.environment = environment
    process.currentDirectoryURL = folder
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    let (ends, end) = AsyncStream.makeStream(of: Int32?.self)
    process.terminationHandler = { end.yield($0.terminationStatus) }
    do {
        try process.run()
    } catch {
        throw ProgramError(errorDescription: "CrossBar couldn't run \(program.lastPathComponent).")
    }
    started(process.processIdentifier)
    let timer = Task {
        try await Task.sleep(for: limit)
        end.yield(nil)
    }
    defer { timer.cancel() }
    // Nil without a value when the task is cancelled.
    if case .some(.some(let status)) = await ends.first(where: { _ in true }) {
        try Task.checkCancellation()
        return status
    }
    let pid = process.processIdentifier
    // Its own task, because sleeping ends at once in a cancelled one.
    await Task {
        process.terminate()
        let deadline = ContinuousClock.now + grace
        while process.isRunning {
            // `Process` gives each program a group of its own, so this ends what it started too.
            if ContinuousClock.now >= deadline { kill(-pid, SIGKILL) }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }.value
    try Task.checkCancellation()
    return nil
}

/// Runs a program and hands `read` the file with what it printed, and its exit status. Nil when it took too long. A
/// file rather than a pipe, which would stay open as long as anything that the program started runs.
package func programOutput<T>(
    _ program: URL, _ arguments: [String], environment: [String: String], limit: Duration, read: (URL, Int32) -> T?
) async throws -> T? {
    let answer = FileManager.default.temporaryDirectory.appendingPathComponent("crossbar-\(UUID().uuidString)")
    guard FileManager.default.createFile(atPath: answer.path, contents: nil, attributes: [.posixPermissions: 0o600]),
          let output = try? FileHandle(forWritingTo: answer) else { return nil }
    defer {
        try? output.close()
        try? FileManager.default.removeItem(at: answer)
    }
    guard let status = try await runProgram(
        program, arguments, environment: environment, output: output, limit: limit, grace: .milliseconds(200)) else { return nil }
    return read(answer, status)
}

package struct ToolResult {
    package var status: Int32
    package var stdout: Data
}

/// Runs a program directly, with no shell, and reads its whole output. Returns nil when it took longer than
/// `limit`; the program has ended by then.
package func runTool(_ path: String, _ arguments: [String], input: Data? = nil, limit: Duration) throws -> ToolResult? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    let stdin = input.map { _ in Pipe() }
    process.standardInput = stdin ?? FileHandle.nullDevice
    do {
        try process.run()
    } catch {
        throw ProgramError(errorDescription: "CrossBar couldn't run \(path).")
    }
    if let stdin, let input {
        // A program that exits before reading its input must not take this process down with SIGPIPE.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? stdin.fileHandleForWriting.write(contentsOf: input)
        try? stdin.fileHandleForWriting.close()
    }
    let deadline = ContinuousClock.now + limit
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    var isRead = false
    // Polled, because reading to the end would wait for as long as the program does.
    while ContinuousClock.now < deadline {
        if isRead {
            guard process.isRunning else { return ToolResult(status: process.terminationStatus, stdout: data) }
            usleep(5000)
        } else {
            var ready = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 20) > 0 else { continue }
            let count = read(ready.fd, &buffer, buffer.count)
            if count > 0 { data.append(contentsOf: buffer.prefix(count)) }
            isRead = count == 0
        }
    }
    process.terminate()
    let grace = ContinuousClock.now + .seconds(2)
    while process.isRunning {
        // `Process` gives each program a group of its own, so this ends what it started too.
        if ContinuousClock.now >= grace { kill(-process.processIdentifier, SIGKILL) }
        usleep(20000)
    }
    return nil
}
