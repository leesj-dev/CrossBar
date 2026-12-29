import Foundation

public struct SessionCatalogSources: Sendable {
    public var desktopSessionsRoot: URL
    /// The sessions of Claude Desktop signed in with an API key.
    public var apiDesktopSessionsRoot: URL?
    public var claudeConfigDir: URL
    public var codexHome: URL
    public var geminiHome: URL?
    public var copilotWorkspaceStorage: URL?
    public var opencodeDataDir: URL?
    public var grokSessionsRoot: URL?

    public init(
        desktopSessionsRoot: URL,
        claudeConfigDir: URL,
        codexHome: URL,
        geminiHome: URL? = nil,
        copilotWorkspaceStorage: URL? = nil,
        opencodeDataDir: URL? = nil,
        grokSessionsRoot: URL? = nil,
        apiDesktopSessionsRoot: URL? = nil
    ) {
        self.desktopSessionsRoot = desktopSessionsRoot
        self.claudeConfigDir = claudeConfigDir
        self.codexHome = codexHome
        self.geminiHome = geminiHome
        self.copilotWorkspaceStorage = copilotWorkspaceStorage
        self.opencodeDataDir = opencodeDataDir
        self.grokSessionsRoot = grokSessionsRoot
        self.apiDesktopSessionsRoot = apiDesktopSessionsRoot
    }

    public static func standard(environment: [String: String], home: URL) -> Self {
        func dir(_ key: String, _ fallback: String) -> URL {
            if let value = environment[key], !value.isEmpty { return URL(fileURLWithPath: value, isDirectory: true) }
            return home.appendingPathComponent(fallback, isDirectory: true)
        }
        let opencode: URL = if let custom = environment["OPENCODE_DATA_DIR"], !custom.isEmpty {
            URL(fileURLWithPath: custom, isDirectory: true)
        } else if let xdg = environment["XDG_DATA_HOME"], !xdg.isEmpty {
            URL(fileURLWithPath: xdg, isDirectory: true).appendingPathComponent("opencode", isDirectory: true)
        } else {
            home.appendingPathComponent(".local/share/opencode", isDirectory: true)
        }
        let desktop = SessionSyncPaths.standard(home: home)
        return Self(
            desktopSessionsRoot: desktop.sessionsRoot,
            claudeConfigDir: dir("CLAUDE_CONFIG_DIR", ".claude"),
            codexHome: dir("CODEX_HOME", ".codex"),
            geminiHome: home.appendingPathComponent(".gemini", isDirectory: true),
            copilotWorkspaceStorage: home.appendingPathComponent("Library/Application Support/Code/User/workspaceStorage", isDirectory: true),
            opencodeDataDir: opencode,
            grokSessionsRoot: dir("GROK_HOME", ".grok").appendingPathComponent("sessions", isDirectory: true),
            apiDesktopSessionsRoot: desktop.apiSessionsRoot)
    }
}

/// This Mac's recent sessions of every tool.
public struct SessionCatalog: Sendable {
    private let claude: ClaudeSessions
    private let codex: CodexSessions
    private let antigravity: AntigravitySessions
    private let copilot: CopilotSessions
    private let opencode: OpenCodeSessions
    private let grok: GrokSessions

    public init(sources: SessionCatalogSources,
                isProcessAlive: @escaping @Sendable (Int32) -> Bool = OpenFileProbe.isAlive,
                processStart: @escaping @Sendable (Int32) -> Date? = OpenFileProbe.startTime,
                openPaths: @escaping @Sendable () -> Set<String> = OpenFileProbe.codexOpenPaths,
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        claude = ClaudeSessions(
            desktopRoots: [sources.desktopSessionsRoot, sources.apiDesktopSessionsRoot].compactMap { $0 },
            configDir: sources.claudeConfigDir, isProcessAlive: isProcessAlive, processStart: processStart)
        codex = CodexSessions(home: sources.codexHome, openPaths: openPaths)
        antigravity = AntigravitySessions(geminiHome: sources.geminiHome, log: log)
        copilot = CopilotSessions(workspaceStorage: sources.copilotWorkspaceStorage)
        opencode = OpenCodeSessions(dataDir: sources.opencodeDataDir, log: log)
        grok = GrokSessions(root: sources.grokSessionsRoot)
    }

    /// Looks at every file's date, but opens only the files whose sessions are then taken from the listing. What a
    /// file yielded is kept, so the next listing opens only what changed.
    public func listing() -> SessionListing {
        SessionListing(
            claude.candidates() + codex.candidates() + antigravity.candidates() + copilot.candidates()
                + opencode.candidates() + grok.candidates())
    }
}
