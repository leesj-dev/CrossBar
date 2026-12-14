import CryptoKit
import Foundation

/// Where Claude Code keeps its sign-in, named as its own source names them (2.1.x): the Keychain item
/// `Claude Code-credentials`, followed by `-` and the first 8 hex digits of the SHA-256 of the config folder
/// when `CLAUDE_CONFIG_DIR` is set. Its account is `$USER`, or `claude-code-user` when that has characters
/// outside `[A-Za-z0-9._-]`. The global config is `.claude.json` in the home folder, or in `CLAUDE_CONFIG_DIR`.
public struct ClaudeCodePaths: Sendable, Equatable {
    public var service: String
    public var account: String
    public var config: URL

    public init(service: String, account: String, config: URL) {
        self.service = service
        self.account = account
        self.config = config
    }

    public static func standard(environment: [String: String], home: URL, userName: String) -> ClaudeCodePaths {
        var service = "Claude Code-credentials"
        var configFolder = home
        if let dir = environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            let digest = SHA256.hash(data: Data(dir.precomposedStringWithCanonicalMapping.utf8))
            service += "-" + digest.map { String(format: "%02x", $0) }.joined().prefix(8)
            configFolder = URL(fileURLWithPath: dir, isDirectory: true)
        }
        let user = environment["USER"].flatMap { $0.isEmpty ? nil : $0 } ?? userName
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let account = !user.isEmpty && user.unicodeScalars.allSatisfy(allowed.contains) ? user : "claude-code-user"
        return ClaudeCodePaths(
            service: service, account: account, config: configFolder.appendingPathComponent(".claude.json"))
    }
}

/// Claude Code's Keychain item. Production goes through `/usr/bin/security`, as Claude Code itself does,
/// so the item's access list already lets it in and macOS asks nothing.
protocol ClaudeKeychain: Sendable {
    /// Nil when there is no item.
    func read() throws -> Data?
    func write(_ data: Data) throws
}

struct SecurityCommandKeychain: ClaudeKeychain {
    let service: String
    let account: String
    var tool = "/usr/bin/security"

    /// The longest line `security -i` reads, as Claude Code measures it. A longer item goes in arguments.
    static let interactiveLineLimit = 4032
    static let itemNotFound: Int32 = 44

    func read() throws -> Data? {
        let result = try runTool(tool, ["find-generic-password", "-a", account, "-w", "-s", service])
        if result.status == Self.itemNotFound { return nil }
        guard result.status == 0 else {
            throw SwitchError("The Keychain refused to read Claude Code's sign-in (security exited with \(result.status)).")
        }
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
        guard result.status == 0 else {
            throw SwitchError("The Keychain refused to save Claude Code's sign-in (security exited with \(result.status)).")
        }
    }
}

/// Claude Code's sign-in as it is now: the whole Keychain item, which also holds MCP servers' tokens, and
/// the account its config names.
struct ClaudeCodeLogin {
    var itemBytes: Data
    var item: [String: Any]
    var oauth: [String: Any]
    var account: [String: Any]?

    /// `accountUuid/organizationUuid`, as CrossBar names a Claude account. The tokens' own ids win; the
    /// config's account fills in for a sign-in from before Claude Code stored them with the tokens.
    var identity: String? {
        ClaudeCodeSignIn.identity(oauth: oauth, account: account)
    }

    var hasRefreshToken: Bool { (oauth["refreshToken"] as? String).map { !$0.isEmpty } ?? false }
}

/// Reads, saves and replaces Claude Code's sign-in. Only `claudeAiOauth` in the Keychain item and
/// `oauthAccount` in the config change; MCP servers' tokens and every other setting stay as they are.
///
/// A Claude Code session that is running keeps working: before it saves renewed tokens it checks that the
/// refresh token it spent is still the stored one, and when it is not it takes the stored sign-in instead,
/// so it moves to the new account at its next renewal rather than writing the old one back.
struct ClaudeCodeSignIn: Sendable {
    let paths: ClaudeCodePaths
    let keychain: any ClaudeKeychain

    static func identity(oauth: [String: Any], account: [String: Any]?) -> String? {
        func text(_ value: Any?) -> String? { (value as? String).flatMap { $0.isEmpty ? nil : $0 } }
        let accountUUID = text(oauth["accountUuid"]) ?? text(account?["accountUuid"])
        guard let accountUUID else { return nil }
        let organizationUUID = text(oauth["accountUuid"]) != nil
            ? text(oauth["organizationUuid"])
            : text(account?["organizationUuid"])
        return [accountUUID, organizationUUID].compactMap { $0 }.joined(separator: "/")
    }

    /// Nil when Claude Code is signed out.
    func current() throws -> ClaudeCodeLogin? {
        guard let bytes = try keychain.read() else { return nil }
        guard let item = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else {
            throw SwitchError("Claude Code's Keychain item is not in a shape CrossBar knows. Nothing was changed.")
        }
        guard let oauth = item["claudeAiOauth"] as? [String: Any] else { return nil }
        return ClaudeCodeLogin(itemBytes: bytes, item: item, oauth: oauth, account: try configAccount())
    }

    /// What a saved copy of `login` holds, with sorted keys so an unchanged sign-in saves the same bytes.
    func payload(of login: ClaudeCodeLogin) throws -> Data {
        var object: [String: Any] = ["claudeAiOauth": login.oauth]
        object["oauthAccount"] = login.account
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    func identity(ofPayload payload: Data) -> String? {
        guard let parts = Self.parts(of: payload) else { return nil }
        return Self.identity(oauth: parts.oauth, account: parts.account)
    }

    /// Writes a saved sign-in over `current`. The Keychain goes first; when the config can't follow, the
    /// previous Keychain item goes back.
    func apply(_ payload: Data, over current: ClaudeCodeLogin?) throws {
        guard let parts = Self.parts(of: payload) else {
            throw SwitchError("CrossBar's saved Claude Code sign-in is damaged. Sign in to that account in Claude Code again.")
        }
        var item = current?.item ?? [:]
        item["claudeAiOauth"] = parts.oauth
        try keychain.write(JSONSerialization.data(withJSONObject: item))
        do {
            if let account = parts.account { try writeConfigAccount(account) }
        } catch {
            if let current { try? keychain.write(current.itemBytes) }
            throw SwitchError("Claude Code's config could not be updated, so its previous sign-in was put back.")
        }
    }

    private static func parts(of payload: Data) -> (oauth: [String: Any], account: [String: Any]?)? {
        guard let object = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any],
              let oauth = object["claudeAiOauth"] as? [String: Any] else { return nil }
        return (oauth, object["oauthAccount"] as? [String: Any])
    }

    private func readConfig() throws -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: paths.config.path) else { return nil }
        guard let config = (try? JSONSerialization.jsonObject(with: Data(contentsOf: paths.config))) as? [String: Any] else {
            throw SwitchError("Claude Code's config (\(paths.config.lastPathComponent)) could not be read. Nothing was changed.")
        }
        return config
    }

    private func configAccount() throws -> [String: Any]? {
        try readConfig()?["oauthAccount"] as? [String: Any]
    }

    /// Replaces only `oauthAccount`, keeping the file's permissions.
    private func writeConfigAccount(_ account: [String: Any]) throws {
        var config = try readConfig() ?? [:]
        config["oauthAccount"] = account
        let data = try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .withoutEscapingSlashes])
        let mode = (try? FileManager.default.attributesOfItem(atPath: paths.config.path))?[.posixPermissions] as? Int ?? 0o600
        try replaceAtomically(data, at: paths.config, mode: mode)
    }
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
        throw SwitchError("CrossBar could not run \(path).")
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
