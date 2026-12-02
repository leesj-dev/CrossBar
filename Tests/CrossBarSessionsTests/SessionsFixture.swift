import Foundation

/// Builds Claude Desktop session folders under a temporary root.
final class SessionsFixture {
    static let acctA = "11111111-1111-4111-8111-111111111111"
    static let orgA = "22222222-2222-4222-8222-222222222222"
    static let acctB = "33333333-3333-4333-8333-333333333333"
    static let orgB = "44444444-4444-4444-8444-444444444444"
    static let keyA = "\(acctA)/\(orgA)"
    static let keyB = "\(acctB)/\(orgB)"

    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("crossbar-sessions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// `local_<uuid>` with a distinguishable last hex digit.
    static func sid(_ n: Int) -> String {
        "local_00000000-0000-4000-8000-" + String(format: "%012d", n)
    }

    /// A compact JSON record the way Claude writes it.
    static func record(id: String, lastActivityAt: Double = 1, archived: Bool? = nil, extra: String = "") -> Data {
        var s = "{\"sessionId\":\"\(id)\",\"lastActivityAt\":\(Int(lastActivityAt))"
        if let archived { s += ",\"isArchived\":\(archived)" }
        if !extra.isEmpty { s += ",\(extra)" }
        return Data((s + "}").utf8)
    }

    @discardableResult
    func folder(_ key: String) throws -> URL {
        let dir = root.appendingPathComponent(key, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    func write(_ data: Data, to folder: URL, name: String, mtime: Date? = nil) throws -> URL {
        let file = folder.appendingPathComponent(name)
        try data.write(to: file)
        if let mtime { try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: file.path) }
        return file
    }

    @discardableResult
    func writeRecord(_ key: String, _ id: String, lastActivityAt: Double = 1, archived: Bool? = nil, mtime: Date? = nil) throws -> URL {
        try write(Self.record(id: id, lastActivityAt: lastActivityAt, archived: archived),
                  to: folder(key), name: "\(id).json", mtime: mtime)
    }
}
