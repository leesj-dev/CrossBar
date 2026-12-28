import Foundation

public struct ClaudeIdentity: Hashable, Codable, Sendable {
    public let account: String
    public let org: String
    public var folderKey: String { "\(account)/\(org)" }

    public init(account: String, org: String) {
        self.account = account
        self.org = org
    }
}

/// Reads the active Claude Desktop account from `main.log`.
public enum ClaudeLog {
    /// Claude Desktop logs this when an account finishes loading its Code sessions.
    /// The pattern is a constant, so it can only fail while it is being written.
    private static let pattern = try! NSRegularExpression( // swiftlint:disable:this force_try
        pattern: #"\[LocalSessionManager\] Initialization succeeded — accountId=([0-9a-f-]{36}), orgId=([0-9a-f-]{36})"#)

    /// The account named in Claude's settings file, `config.json`; nil when it can't be read.
    public static func signedInAccount(config: URL) -> String? {
        guard let data = try? Data(contentsOf: config),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let account = object["lastKnownAccountUuid"] as? String, !account.isEmpty else { return nil }
        return account
    }

    /// The last initialization line wins.
    public static func identity(in text: String) -> ClaudeIdentity? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = pattern.matches(in: text, range: range).last,
              let account = Range(match.range(at: 1), in: text),
              let org = Range(match.range(at: 2), in: text) else { return nil }
        return ClaudeIdentity(account: String(text[account]), org: String(text[org]))
    }

    private static func size(of log: URL) -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: log.path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// Claude rotates `main.log` to `main1.log` at about 10 MiB.
    private static func rotated(_ log: URL) -> URL { log.deletingLastPathComponent().appendingPathComponent("main1.log") }

    /// The last identity at or after `offset`.
    private static func scan(_ log: URL, from offset: UInt64) -> ClaudeIdentity? {
        identity(in: text(of: log, from: offset))
    }

    private static func text(of log: URL, from offset: UInt64) -> String {
        guard let handle = try? FileHandle(forReadingFrom: log) else { return "" }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil, let data = try? handle.readToEnd() else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Looks at the tail first, then the whole file when the tail has no line. Right after a rotation the
    /// new log has no line yet, so the previous log is searched the same way.
    public static func currentIdentity(log: URL, tailBytes: UInt64 = 512 * 1024) -> ClaudeIdentity? {
        latest(in: log, tailBytes: tailBytes) ?? latest(in: rotated(log), tailBytes: tailBytes)
    }

    private static func latest(in log: URL, tailBytes: UInt64) -> ClaudeIdentity? {
        let size = size(of: log)
        if let tail = scan(log, from: size > tailBytes ? size - tailBytes : 0) { return tail }
        return size > tailBytes ? scan(log, from: 0) : nil
    }
}
