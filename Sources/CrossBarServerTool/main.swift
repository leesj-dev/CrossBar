import CrossBarMessages
import CrossBarServer
import Foundation

// The server as a program of its own, for work on the phone page and for tests: CrossBar's messages arrive on stdin and
// the answers leave on stdout, one JSON object per line. It ends when stdin does.

private enum ExitCode {
    static let failed: Int32 = 1
    static let usage: Int32 = 2
    static let newerDatabase: Int32 = 10
    static let unreadable: Int32 = 11
    static let locked: Int32 = 12
    static let badHello: Int32 = 13
}

private let help = """
    usage: crossbar-server run --data-dir <folder> [--page <folder>]
           crossbar-server --version
    """

/// Without its end. A page of a hub's history has about 1 MiB.
private let longestLine = 4 << 20

@Sendable private func log(_ line: String) { fputs(line + "\n", stderr) }

private func end(_ code: Int32, _ reason: String? = nil) -> Never {
    if let reason { log(reason) }
    exit(code)
}

/// A line of the input, or nil for one that is too long.
private typealias Line = Data?

/// Reads on a thread of its own, so that the end of the input ends the program whatever it is doing.
private func readInput() -> AsyncStream<Line> {
    let (lines, output) = AsyncStream<Line>.makeStream()
    Thread.detachNewThread {
        var line = Data()
        var isTooLong = false
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(STDIN_FILENO, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { end(0, "CrossBar closed the connection") }
            var rest = buffer[..<count]
            while !rest.isEmpty {
                let newline = rest.firstIndex(of: 0x0A)
                let part = rest[..<(newline ?? rest.endIndex)]
                isTooLong = isTooLong || line.count + part.count > longestLine
                if isTooLong { line = Data() } else { line.append(contentsOf: part) }
                guard let newline else { break }
                output.yield(isTooLong ? nil : line)
                line = Data()
                isTooLong = false
                rest = rest[rest.index(after: newline)...]
            }
        }
    }
    return lines
}

/// The values of these options, in any order. Nil for anything else.
private func options(_ arguments: [String]) -> (folder: URL, page: URL?)? {
    guard arguments.count.isMultiple(of: 2) else { return nil }
    var values: [String: URL] = [:]
    for index in stride(from: 0, to: arguments.count, by: 2) {
        let name = arguments[index]
        guard ["--data-dir", "--page"].contains(name), values[name] == nil else { return nil }
        values[name] = URL(fileURLWithPath: arguments[index + 1])
    }
    return values["--data-dir"].map { ($0, values["--page"]) }
}

/// `web/dist` in the working directory or in a folder above it.
private func builtPage() -> URL? {
    var folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    while true {
        let page = folder.appendingPathComponent("web/dist")
        if FileManager.default.fileExists(atPath: page.appendingPathComponent("index.html").path) { return page }
        guard folder.path != "/" else { return nil }
        folder.deleteLastPathComponent()
    }
}

private func run(_ folder: URL, page: URL?) async -> Never {
    // Without a reader the app is gone, and writing says so.
    signal(SIGPIPE, SIG_IGN)
    var lines = readInput().makeAsyncIterator()
    guard let first = await lines.next() else { end(0) }
    guard let first else { end(ExitCode.badHello, "the first message is too long") }
    guard case .hello(let hello) = try? LinkMessage.parse(first) else {
        end(ExitCode.badHello, "the first message isn't a hello of protocol \(LinkProtocol.version)")
    }
    let server = if let page {
        LocalServer(dataFolder: folder, page: page, log: log)
    } else {
        LocalServer(dataFolder: folder, pageOrPlaceholders: builtPage(), log: log)
    }
    let writer = Task.detached {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        for await event in server.events {
            guard var line = try? encoder.encode(event) else { continue }
            line.append(0x0A)
            do { try FileHandle.standardOutput.write(contentsOf: line) } catch { end(0) }
        }
    }
    do {
        try await server.start(hello)
    } catch {
        // The server has logged why.
        switch error {
        case .newerDatabase: end(ExitCode.newerDatabase)
        case .unreadableData: end(ExitCode.unreadable)
        case .locked: end(ExitCode.locked)
        case .missingPage, .cannotListen: end(ExitCode.failed)
        }
    }
    while let line = await lines.next() {
        guard let line else {
            log("skipped a message that is too long")
            continue
        }
        do {
            if let message = try LinkMessage.parse(line) { server.send(message) }
        } catch {
            // The reason could quote the line.
            log("skipped a message that can't be read")
        }
    }
    await server.stop()
    await writer.value
    end(0)
}

private let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "--version" where arguments.count == 1:
    print("crossbar-server \(LocalServer.version)")
case "run":
    guard let (folder, page) = options(Array(arguments.dropFirst())) else { end(ExitCode.usage, help) }
    await run(folder, page: page)
default:
    end(ExitCode.usage, help)
}
