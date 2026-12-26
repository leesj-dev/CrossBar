import Foundation

/// Antigravity's Keychain value: go-keyring text around the JSON of a Google sign-in.
struct AntigravityLogin: Equatable, Sendable {
    /// The address the sign-in names, lowercased. Antigravity leaves it out of some of them.
    let email: String?
    /// SHA-256 of the refresh token. Google gives one for a single sign-in of a single account, and it stays
    /// the same while the access token next to it is renewed.
    let session: String?

    init?(_ value: Data) {
        guard let json = Self.json(in: value), let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            return nil
        }
        let sources = [root, root["token"] as? [String: Any] ?? [:]]
        func text(_ name: String) -> String? { sources.lazy.compactMap { nonEmpty($0[name]) }.first }
        let named = Set([text("id_token_email"), text("id_token").flatMap { nonEmpty(jwtClaims($0)["email"]) }]
            .compactMap { $0?.lowercased() })
        // Two different names would leave a guess.
        email = named.count == 1 ? named.first : nil
        session = text("refresh_token").map { sha256Hex(Data($0.utf8)) }
        guard named.count <= 1 else { return nil }
    }

    private static func json(in value: Data) -> Data? {
        let text = String(decoding: value, as: UTF8.self)
        if let base64 = text.dropped("go-keyring-base64:") { return Data(base64Encoded: base64) }
        if let hex = text.dropped("go-keyring-encoded:") { return Data(hex: Data(hex.utf8)) }
        return value
    }
}

private extension String {
    func dropped(_ prefix: String) -> String? { hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil }
}

/// The accounts `agy` names in its own logs, `~/.gemini/antigravity-cli/log/cli-<date>_<time>.log`. It writes
/// `applyAuthResult: email=…` when it has loaded the Keychain item.
struct AntigravityLogs: Sendable {
    let folder: URL

    /// The addresses named after `date`. Lines from before it speak of an earlier sign-in.
    func emails(after date: Date) -> Set<String> {
        var emails: Set<String> = []
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            guard let match = name.wholeMatch(of: /cli-(\d{8}_\d{6})(-.*)?\.log/),
                  let started = Self.date(String(match.1), "yyyyMMdd_HHmmss") else { continue }
            let file = folder.appendingPathComponent(name)
            let modified = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
            guard let modified, modified > date, let text = Self.text(of: file) else { continue }
            for line in text.split(separator: "\n") {
                guard let match = line.firstMatch(of: /applyAuthResult: email=([^,\s]+@[^,\s]+)/) else { continue }
                if Self.time(of: line, in: started) > date { emails.insert(match.1.lowercased()) }
            }
        }
        return emails
    }

    /// A line starts with `I1227 04:45:39.123456`, which has no year. One without a time counts as written
    /// when the log began, so a doubt makes it too old rather than too new.
    private static func time(of line: Substring, in started: Date) -> Date {
        guard let match = line.prefixMatch(of: /[IWEF](\d{4} \d{2}:\d{2}:\d{2})/) else { return started }
        let year = Calendar(identifier: .gregorian).component(.year, from: started)
        // The first one from the start of the log on; it can run past New Year.
        return [year, year + 1].lazy
            .compactMap { date("\($0)\(match.1)", "yyyyMMdd HH:mm:ss") }
            .first { $0 >= started.addingTimeInterval(-1) } ?? started
    }

    private static func date(_ text: String, _ format: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter.date(from: text)
    }

    /// The end of a long log is enough: what counts is the last sign-in.
    private static func text(of file: URL, limit: UInt64 = 8 << 20) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), (try? handle.seek(toOffset: size > limit ? size - limit : 0)) != nil,
              let data = try? handle.readToEnd() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// The sign-in state Antigravity keeps outside its Keychain item. The files' contents are never read.
struct AntigravitySurroundings: Encodable, Equatable, Sendable {
    /// The size of `antigravity-unified-session`, an empty file that says which kind of sign-in is in use. Nil
    /// when there is none.
    var unifiedSession: Int?
    /// Token files Antigravity uses when it can't use the Keychain, by name, with their size and date. One
    /// that changed holds a sign-in the Keychain item doesn't tell about.
    var tokenFiles: [String: String] = [:]

    init(gemini: URL) {
        func attributes(_ url: URL) -> [FileAttributeKey: Any]? { try? FileManager.default.attributesOfItem(atPath: url.path) }
        unifiedSession = attributes(gemini.appendingPathComponent("antigravity-unified-session"))
            .map { ($0[.size] as? NSNumber)?.intValue ?? 0 }
        for folder in ["", "antigravity", "antigravity-cli"] {
            let url = folder.isEmpty ? gemini : gemini.appendingPathComponent(folder)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? [] {
                // `mcp-oauth-tokens.json` and its like belong to MCP servers.
                guard name.contains("oauth-token"), !name.hasPrefix("mcp"), !name.hasPrefix("a2a"), !name.hasSuffix(".lock"),
                      let file = attributes(url.appendingPathComponent(name)) else { continue }
                let size = (file[.size] as? NSNumber)?.intValue ?? 0
                let date = (file[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                tokenFiles["\(folder)/\(name)"] = "\(size) \(date)"
            }
        }
    }

    /// The same text for the same state, which is kept with each copy.
    var mark: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(self)).map(sha256Hex) ?? ""
    }
}

/// The app's own tag for the account it loaded, in `credential-user-scope`: a digest of the Google account's
/// number. It names no one, but it is the same whenever the same account is loaded.
struct AntigravityScope: Equatable, Sendable {
    var tag: String
    var writtenAt: Date

    init?(file: URL) {
        guard let data = try? Data(contentsOf: file), data.count <= 256,
              let date = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date else { return nil }
        tag = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        writtenAt = date
        guard !tag.isEmpty else { return nil }
    }
}

/// The programs that hold Antigravity's sign-in in memory and would write it back.
struct AntigravityProcesses: Equatable, Sendable {
    var terminal = 0
    var editor = 0
    /// The desktop app's own server, which can outlive it for a moment.
    var appServer = 0

    /// `ownPID` is this process, whose own `agy` runs read limits with a sign-in of their own.
    init(_ processes: [RunningProcess], ownPID: Int32) {
        let table = ProcessTable(processes)
        for process in processes {
            if process.names.contains("agy") {
                let isOwn = process.parent == ownPID || table.ancestors(of: process).contains {
                    $0.pid == ownPID || !$0.names.isDisjoint(with: ["CrossBar", "crossbar"])
                }
                if !isOwn { terminal += 1 }
            } else if Self.isEditor(process) {
                editor += 1
            } else if process.isInside(["Antigravity.app"]), process.names.contains("language_server") {
                appServer += 1
            }
        }
    }

    /// The editor is a separate app next to Antigravity.app, with `antigravity-ide` as its data folder.
    private static func isEditor(_ process: RunningProcess) -> Bool {
        let bundles = process.executable.split(separator: "/").filter { $0.hasSuffix(".app") }
        if let bundle = bundles.first, bundle.hasPrefix("Antigravity"), bundle != "Antigravity.app" { return true }
        return process.names.contains { $0.hasPrefix("language_server") }
            && process.arguments?.contains { $0.contains("antigravity-ide") } == true
    }

    /// Why a change has to wait. Nil when nothing CrossBar can't quit is running.
    var refusal: String? {
        if terminal > 0 { return "Quit the Antigravity CLI (agy) first. CrossBar can't quit it, and it would sign the old account back in." }
        if editor > 0 { return "Quit the Antigravity editor first. CrossBar can't change the account while it is open." }
        return nil
    }
}
