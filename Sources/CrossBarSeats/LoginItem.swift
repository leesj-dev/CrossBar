import Foundation
import os

/// The Keychain item an app keeps its own sign-in in.
protocol LoginItem: Sendable {
    /// Nil when there is no item.
    func read() throws -> Data?
    func write(_ data: Data) throws
    func delete() throws
    /// When the item was last written. Nil when there is no item.
    func modifiedAt() throws -> Date?
    /// Whether the service has any item at all, under this account name or another.
    func serviceHasItem() throws -> Bool
}

/// Goes through `/usr/bin/security`, as Claude Code and Antigravity do themselves, so the item's access list
/// already lets it in and macOS asks nothing.
struct SecurityCommandItem: LoginItem {
    let app: SeatApp
    let service: String
    let account: String
    var tool = "/usr/bin/security"

    /// The longest line `security -i` reads, as Claude Code measures it. A longer item goes in arguments.
    static let interactiveLineLimit = 4032
    static let itemNotFound: Int32 = 44

    func read() throws -> Data? {
        let result = try runTool(tool, ["find-generic-password", "-a", account, "-w", "-s", service])
        if result.status == Self.itemNotFound { return nil }
        guard result.status == 0 else { throw refused("read", result) }
        var output = result.stdout
        while output.last == UInt8(ascii: "\n") { output.removeLast() }
        // `-w` prints a value that isn't printable text as hex.
        if (try? JSONSerialization.jsonObject(with: output)) == nil, let decoded = Data(hex: output) {
            return decoded
        }
        return output
    }

    func write(_ data: Data) throws {
        let hex = data.map { String(format: "%02x", $0) }.joined()
        let line = "add-generic-password -U -a \"\(account)\" -s \"\(service)\" -X \"\(hex)\"\n"
        let result = line.utf8.count <= Self.interactiveLineLimit
            ? try runTool(tool, ["-i"], input: Data(line.utf8))
            : try runTool(tool, ["add-generic-password", "-U", "-a", account, "-s", service, "-X", hex])
        guard result.status == 0 else { throw refused("save", result) }
    }

    func delete() throws {
        let result = try runTool(tool, ["delete-generic-password", "-a", account, "-s", service])
        guard result.status == 0 || result.status == Self.itemNotFound else { throw refused("clear", result) }
    }

    func modifiedAt() throws -> Date? {
        // Without `-w` only the item's attributes are printed.
        let result = try runTool(tool, ["find-generic-password", "-a", account, "-s", service])
        if result.status == Self.itemNotFound { return nil }
        guard result.status == 0 else { throw refused("read", result) }
        return Self.modificationDate(in: String(decoding: result.stdout, as: UTF8.self))
    }

    func serviceHasItem() throws -> Bool {
        let result = try runTool(tool, ["find-generic-password", "-s", service])
        if result.status == Self.itemNotFound { return false }
        guard result.status == 0 else { throw refused("read", result) }
        return true
    }

    /// The line reads `"mdat"<timedate>=0x3230…  "20261222032135Z\000"`, in UTC.
    static func modificationDate(in attributes: String) -> Date? {
        guard let line = attributes.split(separator: "\n").first(where: { $0.contains("\"mdat\"") }),
              let match = line.firstMatch(of: /"(\d{14})Z/) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMddHHmmss"
        return formatter.date(from: String(match.1))
    }

    private func refused(_ action: String, _ result: ToolResult) -> SeatError {
        SeatError("The Keychain refused to \(action) \(app.displayName)'s sign-in (security exited with \(result.status)).")
    }
}

/// An item held in memory, for tests.
final class MemoryLoginItem: LoginItem {
    private let state = OSAllocatedUnfairLock<(data: Data?, modified: Date?)>(initialState: (nil, nil))

    func read() throws -> Data? { state.withLock { $0.data } }
    func write(_ data: Data) throws { set(data, at: Date()) }
    func delete() throws { state.withLock { $0 = (nil, nil) } }
    func modifiedAt() throws -> Date? { state.withLock { $0.modified } }
    func serviceHasItem() throws -> Bool { state.withLock { $0.data != nil } }

    func set(_ data: Data?, at date: Date) { state.withLock { $0 = (data, data == nil ? nil : date) } }
}

struct ToolResult {
    var status: Int32
    var stdout: Data
}

/// Runs a program directly, with no shell, and reads its whole output before waiting for it.
func runTool(_ path: String, _ arguments: [String], input: Data? = nil) throws -> ToolResult {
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
        throw SeatError("CrossBar could not run \(path).")
    }
    if let stdin, let input {
        // A program that exits before reading its input must not take this process down with SIGPIPE.
        signal(SIGPIPE, SIG_IGN)
        try? stdin.fileHandleForWriting.write(contentsOf: input)
        try? stdin.fileHandleForWriting.close()
    }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return ToolResult(status: process.terminationStatus, stdout: data)
}

extension Data {
    /// Nil unless `hex` is an even number of hex digits.
    init?(hex: Data) {
        guard hex.count % 2 == 0, !hex.isEmpty else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(String(decoding: hex[index..<next], as: UTF8.self), radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}

func nonEmpty(_ value: Any?) -> String? { (value as? String).flatMap { $0.isEmpty ? nil : $0 } }

/// The claims of a JWT, without checking its signature. A malformed token yields none.
func jwtClaims(_ token: String) -> [String: Any] {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { return [:] }
    var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
    guard let payload = Data(base64Encoded: base64) else { return [:] }
    return (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] ?? [:]
}
