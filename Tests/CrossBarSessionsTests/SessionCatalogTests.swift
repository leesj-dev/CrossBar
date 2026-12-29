import libzstd
import XCTest
@testable import CrossBarSessions

final class SessionCatalogTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var desktop: URL { root.appendingPathComponent("desktop") }
    private var claude: URL { root.appendingPathComponent("claude") }
    private var codex: URL { root.appendingPathComponent("codex") }
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("crossbar-catalog-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    private func catalog(alive: @escaping @Sendable (Int32) -> Bool = { _ in false },
                         open: @escaping @Sendable () -> Set<String> = { [] },
                         started: @escaping @Sendable (Int32) -> Date? = { _ in nil }) -> SessionCatalog {
        SessionCatalog(sources: SessionCatalogSources(desktopSessionsRoot: desktop, claudeConfigDir: claude, codexHome: codex),
                       isProcessAlive: alive, processStart: started, openPaths: open)
    }

    @discardableResult
    private func write(_ text: String, _ url: URL, mtime: Date? = nil) throws -> URL {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        if let mtime { try fm.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path) }
        return url
    }

    private func desktopRecord(account: String, id: String, cli: String? = nil, title: String = "T", cwd: String? = "/work/a",
                               last: Int, archived: Bool = false, host: String? = nil) throws {
        var s = "{\"sessionId\":\"local_\(id)\",\"title\":\"\(title)\",\"lastActivityAt\":\(last),\"isArchived\":\(archived)"
        if let cli { s += ",\"cliSessionId\":\"\(cli)\"" }
        if let cwd { s += ",\"cwd\":\"\(cwd)\"" }
        if let host { s += ",\"sshConfig\":{\"sshHost\":\"\(host)\",\"sshPort\":22}" }
        try write(s + "}", desktop.appendingPathComponent("\(account)/org/local_\(id).json"))
    }

    private func transcript(_ project: String, _ id: String, lines: [String], mtime: Date? = nil) throws {
        try write(lines.joined(separator: "\n") + "\n",
                  claude.appendingPathComponent("projects/\(project)/\(id).jsonl"), mtime: mtime)
    }

    func test_aSessionOverSSHNamesItsHostUnlessItsTranscriptIsHere() throws {
        try desktopRecord(account: "a", id: "1", cli: "c1", last: 2_000_000, host: "macmini")
        try desktopRecord(account: "a", id: "2", cli: "c2", last: 1_000_000, host: "macmini")
        try transcript("p", "c2", lines: [#"{"type":"user","cwd":"/work/a","message":{"content":"Hi"}}"#])
        try desktopRecord(account: "a", id: "3", cli: "c3", last: 3_000_000, host: "macmini")
        try transcript("ssh-c3", "c3", lines: [#"{"type":"user","cwd":"/work/a","message":{"content":"Hi"}}"#])
        // After a new conversation in the same session, and once the app no longer has the session.
        try transcript("ssh-c3", "c4", lines: [#"{"type":"user","cwd":"/work/a","message":{"content":"Hi"}}"#])
        try transcript("p", "gone", lines: [#"{"type":"user","cwd":"/work/a","message":{"content":"Hi"}}"#], mtime: .distantPast)
        try transcript("ssh-gone", "gone", lines: [#"{"type":"user","cwd":"/work/a","message":{"content":"Hi"}}"#])
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: catalog().all().map { ($0.sessionID, $0.host) }),
                       ["c1": "macmini", "c2": nil, "c3": "macmini", "c4": "macmini", "gone": nil], "the app's copy of the transcript is not the session")
    }

    func test_subagentsAreNoSessions() throws {
        let agent = #"{"type":"user","isSidechain":true,"agentId":"a1","sessionId":"s1","cwd":"/work/a","message":{"content":"Fetch"}}"#
        try transcript("p", "s1", lines: [#"{"type":"user","cwd":"/work/a","message":{"content":"Hi"}}"#])
        try transcript("p", "agent-a1", lines: [agent])
        try transcript("p/s1/subagents", "agent-a2", lines: [agent])
        func rollout(_ folder: String, _ id: String, _ more: String) throws {
            try write(#"{"type":"session_meta","payload":{"id":"\#(id)"\#(more)}}"# + "\n", codex.appendingPathComponent("\(folder)/rollout-\(id).jsonl"))
        }
        try rollout("sessions/2026", "Main", #","source":"vscode","thread_source":"user""#)
        try rollout("sessions/2026", "fork", #","source":"vscode","forked_from_id":"Main""#)
        try rollout("sessions/2026", "guard", #","source":{"subagent":{"other":"guardian"}},"thread_source":"guardian_review","parent_thread_id":"Main""#)
        try rollout("sessions/2026", "review", #","source":{"subagent":"review"}"#)
        try rollout("archived_sessions", "spawned", #","source":{"subagent":{"thread_spawn":{"parent_thread_id":"guard","depth":2}}}"#)
        XCTAssertEqual(Set(catalog().all().map(\.id)), ["claudeCode:s1", "codex:Main", "codex:fork"])
        XCTAssertEqual(CodexRollouts(home: codex).parents(), ["guard": "main", "spawned": "guard"])
    }

    func test_desktopRecordsDeduplicateAcrossAccounts() throws {
        try desktopRecord(account: "a", id: "1", title: "Old", last: 1_000_000, archived: false)
        try desktopRecord(account: "b", id: "1", title: "New", last: 2_000_000)
        let rows = catalog().all()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].title, "New")
        XCTAssertEqual(rows[0].lastActivity, Date(timeIntervalSince1970: 2000))
        XCTAssertEqual(rows[0].tool, .claudeCode)
        XCTAssertEqual(rows[0].projectPath, "/work/a")
        XCTAssertEqual(rows[0].sessionID, "local_1")
        XCTAssertEqual(rows[0].id, "claudeCode:local_1")
    }

    func test_rereadFollowsChangedAndDeletedDesktopRecords() throws {
        try desktopRecord(account: "a", id: "1", title: "Before", last: 1000)
        try desktopRecord(account: "a", id: "2", last: 1000)
        let catalog = catalog()
        XCTAssertEqual(catalog.all().map(\.title).sorted(), ["Before", "T"])

        try desktopRecord(account: "a", id: "1", title: "After", last: 2000)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)],
                             ofItemAtPath: desktop.appendingPathComponent("a/org/local_1.json").path)
        try fm.removeItem(at: desktop.appendingPathComponent("a/org/local_2.json"))
        XCTAssertEqual(catalog.all().map(\.title), ["After"])
    }

    /// The sync rewrites a record and puts the winner's modification time back on it.
    func test_rereadFollowsARecordRewrittenWithTheSameModificationTime() throws {
        let file = desktop.appendingPathComponent("a/org/local_1.json")
        let time = Date(timeIntervalSince1970: 1_900_000_000)
        try desktopRecord(account: "a", id: "1", last: 1000)
        try fm.setAttributes([.modificationDate: time], ofItemAtPath: file.path)
        let catalog = catalog()
        XCTAssertEqual(catalog.all().map(\.sessionID), ["local_1"])

        try desktopRecord(account: "a", id: "1", last: 1000, archived: true)
        try fm.setAttributes([.modificationDate: time], ofItemAtPath: file.path)
        XCTAssertEqual(catalog.all(), [])
    }

    func test_archivedDesktopSessionsAreHidden() throws {
        try desktopRecord(account: "a", id: "1", last: 1000, archived: true)
        try desktopRecord(account: "a", id: "2", last: 1000)
        XCTAssertEqual(catalog().all().map(\.sessionID), ["local_2"])
    }

    func test_cliTitleFallsBackInOrder() throws {
        try transcript("p", "s1", lines: [
            #"{"type":"user","cwd":"/x","message":{"content":"hello"}}"#,
            #"{"type":"summary","summary":"Sum1"}"#,
            #"{"type":"custom-title","customTitle":"First"}"#,
            "garbage",
            #"{"type":"custom-title","customTitle":"Last"}"#,
            #"{"type":"summary","summary":"Sum2"}"#])
        try transcript("p", "s2", lines: [
            #"{"type":"summary","summary":"Sum1"}"#,
            #"{"type":"summary","summary":"Sum2"}"#])
        let long = String(repeating: "x", count: 100)
        try transcript("p", "s3", lines: [
            #"{"type":"user","message":{"content":[{"type":"text","text":"parts"}]}}"#,
            #"{"type":"user","cwd":"/y","message":{"content":"  \#(long)\nsecond line"}}"#])
        try transcript("p", "s4", lines: [#"{"type":"assistant"}"#])
        let rows = Dictionary(uniqueKeysWithValues: catalog().all().map { ($0.sessionID, $0) })
        XCTAssertEqual(rows["s1"]?.title, "Last")
        XCTAssertEqual(rows["s1"]?.projectPath, "/x")
        XCTAssertEqual(rows["s2"]?.title, "Sum2")
        XCTAssertEqual(rows["s3"]?.title, String(repeating: "x", count: 80))
        XCTAssertEqual(rows["s3"]?.projectPath, "/y")
        XCTAssertEqual(rows["s4"]?.title, "Untitled session")
        XCTAssertNil(rows["s4"]?.projectPath)
    }

    func test_desktopAndCLICopiesMergeIntoOneRow() throws {
        try desktopRecord(account: "a", id: "1", cli: "cli-1", title: "Desktop title", last: 1_000_000)
        try transcript("p", "cli-1", lines: [#"{"type":"summary","summary":"CLI title"}"#],
                       mtime: Date(timeIntervalSince1970: 5000))
        let rows = catalog().all()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].title, "Desktop title")
        XCTAssertEqual(rows[0].sessionID, "cli-1")
        XCTAssertEqual(rows[0].lastActivity, Date(timeIntervalSince1970: 5000))
    }

    func test_codexTitleComesFromSessionIndex() throws {
        try write(#"{"type":"session_meta","payload":{"id":"c1","cwd":"/codex/dir"}}"# + "\n",
                  codex.appendingPathComponent("sessions/2026/11/12/rollout-a.jsonl"), mtime: Date(timeIntervalSince1970: 3000))
        try write(#"{"type":"session_meta","payload":{"id":"c2"}}"# + "\n",
                  codex.appendingPathComponent("sessions/2026/11/12/rollout-b.jsonl"), mtime: Date(timeIntervalSince1970: 2000))
        try write(#"{"type":"session_meta","payload":{"id":"c3"}}"# + "\n",
                  codex.appendingPathComponent("archived_sessions/rollout-c.jsonl"))
        try write(#"{"type":"other","payload":{"id":"c4"}}"# + "\n",
                  codex.appendingPathComponent("sessions/rollout-d.jsonl"))
        try write(["{\"id\":\"c1\",\"thread_name\":\"Old name\"}", "junk", "{\"id\":\"c1\",\"thread_name\":\"Final name\"}"]
            .joined(separator: "\n"), codex.appendingPathComponent("session_index.jsonl"))
        let rows = catalog().all()
        XCTAssertEqual(rows.map(\.sessionID), ["c1", "c2"])
        XCTAssertEqual(rows[0].title, "Final name")
        XCTAssertEqual(rows[0].projectPath, "/codex/dir")
        XCTAssertEqual(rows[0].tool, .codex)
        XCTAssertEqual(rows[1].title, "Untitled session")
        XCTAssertNil(rows[1].projectPath)
    }

    func test_codexReadsCompressedRollouts() throws {
        let raw = Data((#"{"type":"session_meta","payload":{"id":"z1","cwd":"/z"}}"# + "\n" + #"{"type":"x"}"# + "\n").utf8)
        let bound = ZSTD_compressBound(raw.count)
        var out = [UInt8](repeating: 0, count: bound)
        let n = raw.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in ZSTD_compress(dst.baseAddress, bound, src.baseAddress, raw.count, 3) }
        }
        XCTAssertEqual(ZSTD_isError(n), 0)
        let url = codex.appendingPathComponent("sessions/2026/rollout-z.jsonl.zst")
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(out[0..<n]).write(to: url)
        let rows = catalog().all()
        XCTAssertEqual(rows.map(\.sessionID), ["z1"])
        XCTAssertEqual(rows[0].projectPath, "/z")
    }

    /// Opening the list costs about the same however long the history is.
    func test_onlyTheFilesOfTheSessionsTakenAreRead() throws {
        for i in 1...5 {
            try transcript("p", "s\(i)", lines: [#"{"type":"summary","summary":"Before"}"#], mtime: Date(timeIntervalSince1970: Double(i) * 100))
        }
        var listing = catalog().listing()
        XCTAssertEqual(listing.next(2).map(\.sessionID), ["s5", "s4"])
        for i in [2, 4] { try transcript("p", "s\(i)", lines: [#"{"type":"summary","summary":"After"}"#]) }
        XCTAssertEqual(listing.next(9).map(\.title), ["Before", "After", "Before"], "only s5, s4 and s3 had been read")
    }

    func test_aSessionThatCannotBeReadTakesNoPlace() throws {
        for (id, time) in [("a", 300.0), ("gone", 200), ("b", 100)] {
            try transcript("p", id, lines: [#"{"type":"summary","summary":"S"}"#], mtime: Date(timeIntervalSince1970: time))
        }
        var listing = catalog().listing()
        try fm.removeItem(at: claude.appendingPathComponent("projects/p/gone.jsonl"))
        XCTAssertEqual(listing.next(2).map(\.sessionID), ["a", "b"])
        XCTAssertFalse(listing.hasMore)
    }

    func test_anOlderCopyDoesNotComeBackOnALaterPage() throws {
        for (file, id, time) in [("1", "dup", 300.0), ("2", "x", 200), ("3", "dup", 100), ("4", "y", 50)] {
            try write(#"{"type":"session_meta","payload":{"id":"\#(id)"}}"# + "\n",
                      codex.appendingPathComponent("sessions/rollout-\(file).jsonl"), mtime: Date(timeIntervalSince1970: time))
        }
        var listing = catalog().listing()
        let pages = [listing.next(1), listing.next(1), listing.next(1), listing.next(1)]
        XCTAssertEqual(pages.map { $0.map(\.sessionID) }, [["dup"], ["x"], ["y"], []])
    }

    func test_claudeSessionRunsWhilePIDIsAlive() throws {
        try transcript("p", "live", lines: [#"{"type":"summary","summary":"A"}"#])
        try transcript("p", "dead", lines: [#"{"type":"summary","summary":"B"}"#])
        try transcript("p", "other", lines: [#"{"type":"summary","summary":"C"}"#])
        try write(#"{"pid":111,"sessionId":"live"}"#, claude.appendingPathComponent("sessions/111.json"))
        try write(#"{"pid":222,"sessionId":"dead"}"#, claude.appendingPathComponent("sessions/222.json"))
        try write(#"{"pid":111,"sessionId":"mismatch"}"#, claude.appendingPathComponent("sessions/333.json"))
        let rows = Dictionary(uniqueKeysWithValues: catalog(alive: { $0 == 111 }).all().map { ($0.sessionID, $0) })
        XCTAssertEqual(rows["live"]?.isRunning, true)
        XCTAssertEqual(rows["dead"]?.isRunning, false)
        XCTAssertEqual(rows["other"]?.isRunning, false)
    }

    /// The file outlives its process, whose number another program can then have.
    func test_claudeSessionOfAnEarlierProcessWithTheSameNumberDoesNotRun() throws {
        let start = Date(timeIntervalSince1970: 1_790_000_000) // Mon Sep 21 14:13:20 2026 UTC
        let sessions = [
            "same": #""procStart":"Mon Sep 21 14:13:20 2026""#,
            "reused": #""procStart":"Sun Sep 20 09:00:00 2026""#,
            "elsewhere": #""pidDomain":"linux""#,
            "untimed": #""pidDomain":"darwin""#
        ]
        for (index, (id, field)) in sessions.enumerated() {
            try transcript("p", id, lines: [#"{"type":"summary","summary":"S"}"#])
            try write("{\"pid\":\(index + 1),\"sessionId\":\"\(id)\",\(field)}",
                      claude.appendingPathComponent("sessions/\(index + 1).json"))
        }
        let rows = catalog(alive: { _ in true }, started: { _ in start }).all()
        XCTAssertEqual(Set(rows.filter(\.isRunning).map(\.sessionID)), ["same", "untimed"])
    }

    func test_desktopRowRunsWhenItsCLISessionRuns() throws {
        try desktopRecord(account: "a", id: "1", cli: "cli-1", last: 1000)
        try write(#"{"pid":7,"sessionId":"cli-1"}"#, claude.appendingPathComponent("sessions/7.json"))
        XCTAssertEqual(catalog(alive: { $0 == 7 }).all().first?.isRunning, true)
    }

    func test_codexRunningFollowsTaskOneFinding() throws {
        try write(#"{"type":"session_meta","payload":{"id":"open"}}"# + "\n",
                  codex.appendingPathComponent("sessions/2026/rollout-open.jsonl"), mtime: now.addingTimeInterval(-9999))
        try write(#"{"type":"session_meta","payload":{"id":"fresh"}}"# + "\n",
                  codex.appendingPathComponent("sessions/2026/rollout-fresh.jsonl"), mtime: now)
        // libproc reports /private/var/...; the temp directory is spelled /var/... . Both sides get resolved.
        let resolved = codex.appendingPathComponent("sessions/2026/rollout-open.jsonl").resolvingSymlinksInPath().path
        let unresolved = codex.appendingPathComponent("sessions/2026/rollout-open.jsonl").path
        let aliased = resolved.hasPrefix("/private") ? resolved : "/private" + resolved
        XCTAssertNotEqual(aliased, unresolved)
        let rows = Dictionary(uniqueKeysWithValues: catalog(open: { [aliased] }).all().map { ($0.sessionID, $0) })
        XCTAssertEqual(rows["open"]?.isRunning, true)
        // No 120-second fallback: a recent file that nobody holds open is not running.
        XCTAssertEqual(rows["fresh"]?.isRunning, false)
    }

    func test_symlinkedSessionsAndProjectFoldersAreFollowed() throws {
        let real = root.appendingPathComponent("real-codex-sessions")
        try write(#"{"type":"session_meta","payload":{"id":"L1"}}"# + "\n", real.appendingPathComponent("2026/rollout-l.jsonl"))
        try fm.createDirectory(at: codex, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: codex.appendingPathComponent("sessions"), withDestinationURL: real)
        let realProject = root.appendingPathComponent("real-project")
        try write(#"{"type":"summary","summary":"Linked"}"# + "\n", realProject.appendingPathComponent("lnk.jsonl"))
        try fm.createDirectory(at: claude.appendingPathComponent("projects"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: claude.appendingPathComponent("projects/p"), withDestinationURL: realProject)
        XCTAssertEqual(Set(catalog().all().map(\.sessionID)), ["L1", "lnk"])
    }

    func test_duplicateSessionIDsKeepTheLatestCopy() throws {
        try transcript("p1", "dup", lines: [#"{"type":"summary","summary":"Old"}"#], mtime: Date(timeIntervalSince1970: 100))
        try transcript("p2", "dup", lines: [#"{"type":"summary","summary":"New"}"#], mtime: Date(timeIntervalSince1970: 200))
        try desktopRecord(account: "a", id: "1", cli: "same", title: "Early", last: 1000)
        try desktopRecord(account: "b", id: "2", cli: "same", title: "Later", last: 9000)
        let rows = Dictionary(uniqueKeysWithValues: catalog().all().map { ($0.sessionID, $0) })
        XCTAssertEqual(rows["dup"]?.title, "New")
        XCTAssertEqual(rows["same"]?.title, "Later")
        XCTAssertEqual(catalog().all().count, 2)
    }

    func test_equalActivityDuplicatesResolveByPath() throws {
        try desktopRecord(account: "b", id: "1", title: "FromB", last: 1000)
        try desktopRecord(account: "a", id: "1", title: "FromA", last: 1000)
        XCTAssertEqual(catalog().all().first?.title, "FromA")
    }

    func test_emptyStringsCountAsAbsent() throws {
        try write(#"{"sessionId":"local_1","cliSessionId":"c1","title":"","cwd":"","lastActivityAt":1000}"#,
                  desktop.appendingPathComponent("a/org/local_1.json"))
        try transcript("p", "c1", lines: [#"{"type":"summary","summary":"From CLI"}"#, #"{"type":"user","cwd":"","message":{"content":"x"}}"#])
        try transcript("p", "e1", lines: [#"{"type":"summary","summary":"Sum"}"#, #"{"type":"custom-title","customTitle":""}"#,
                                          #"{"type":"user","cwd":""}"#])
        let rows = Dictionary(uniqueKeysWithValues: catalog().all().map { ($0.sessionID, $0) })
        XCTAssertEqual(rows["c1"]?.title, "From CLI")
        XCTAssertNil(rows["c1"]?.projectPath)
        XCTAssertEqual(rows["c1"]?.resumeCommand, "claude --resume c1")
        XCTAssertEqual(rows["e1"]?.title, "Sum")
        XCTAssertNil(rows["e1"]?.projectPath)
    }

    func test_resumeCommandQuotesPath() {
        let a = SessionSummary(tool: .claudeCode, sessionID: "abc", title: "t",
                               projectPath: "/tmp/it's here", lastActivity: now, isRunning: false)
        XCTAssertEqual(a.resumeCommand, "cd '/tmp/it'\\''s here' && claude --resume abc")
        let b = SessionSummary(tool: .codex, sessionID: "x", title: "t",
                               projectPath: nil, lastActivity: now, isRunning: false)
        XCTAssertEqual(b.resumeCommand, "codex resume x")
        XCTAssertEqual(SessionTool.claudeCode.label, "Claude Code")
        XCTAssertEqual(SessionTool.codex.label, "Codex")
    }

    /// The id comes from a file name or from another Mac, and the command is pasted into a shell.
    func test_resumeCommandQuotesAnUnusualSessionID() {
        func command(_ tool: SessionTool, _ sessionID: String) -> String {
            SessionSummary(tool: tool, sessionID: sessionID, title: "t", projectPath: nil,
                           lastActivity: now, isRunning: false).resumeCommand
        }
        XCTAssertEqual(command(.claudeCode, "a; rm -r x"), "claude --resume 'a; rm -r x'")
        XCTAssertEqual(command(.codex, "$(id)'s"), "codex resume '$(id)'\\''s'")
        XCTAssertEqual(command(.opencode, ""), "opencode --session ''")
        XCTAssertEqual(command(.grok, "01J-ab_c.9"), "grok --resume 01J-ab_c.9")
    }

    func test_missingSourcesGiveEmptyList() {
        XCTAssertEqual(catalog().all(), [])
    }

    func test_standardSourcesFollowEnvironment() {
        let home = URL(fileURLWithPath: "/Users/u")
        let d = SessionCatalogSources.standard(environment: [:], home: home)
        XCTAssertEqual(d.desktopSessionsRoot.path, "/Users/u/Library/Application Support/Claude/claude-code-sessions")
        XCTAssertEqual(d.apiDesktopSessionsRoot?.path, "/Users/u/Library/Application Support/Claude-3p/claude-code-sessions")
        XCTAssertEqual(d.claudeConfigDir.path, "/Users/u/.claude")
        XCTAssertEqual(d.codexHome.path, "/Users/u/.codex")
        let e = SessionCatalogSources.standard(environment: ["CLAUDE_CONFIG_DIR": "/c", "CODEX_HOME": "/x"], home: home)
        XCTAssertEqual(e.claudeConfigDir.path, "/c")
        XCTAssertEqual(e.codexHome.path, "/x")
        let f = SessionCatalogSources.standard(environment: ["CLAUDE_CONFIG_DIR": "", "CODEX_HOME": ""], home: home)
        XCTAssertEqual(f.claudeConfigDir.path, "/Users/u/.claude")
    }

    func test_pagesGoAcrossTheTools() throws {
        // Interleave timestamps across Claude transcripts, Codex rollouts, and Desktop-only records.
        for i in 1...4 {
            try transcript("p", "cl-\(i)", lines: [#"{"type":"summary","summary":"CL \#(i)"}"#],
                           mtime: Date(timeIntervalSince1970: Double(i * 100)))
            try write(#"{"type":"session_meta","payload":{"id":"cx-\#(i)"}}"# + "\n",
                      codex.appendingPathComponent("sessions/rollout-\(i).jsonl"),
                      mtime: Date(timeIntervalSince1970: Double(i * 100 + 50)))
        }
        try desktopRecord(account: "a", id: "desk1", title: "Desktop Only", last: 275_000)

        var listing = catalog().listing()
        let collected = listing.next(3) + listing.next(3)
        XCTAssertTrue(listing.hasMore)
        let last = listing.next(3)
        XCTAssertFalse(listing.hasMore)
        XCTAssertEqual((collected + last).map(\.sessionID), [
            "cx-4", "cl-4", "cx-3", "cl-3", "local_desk1", "cx-2", "cl-2", "cx-1", "cl-1"
        ])
    }

    func test_theListExcludesArchivedDesktopAndMatchingCLITranscript() throws {
        try desktopRecord(account: "a", id: "arch", cli: "cli-arch", title: "Archived", last: 5_000_000, archived: true)
        try transcript("p", "cli-arch", lines: [#"{"type":"summary","summary":"Should stay hidden"}"#],
                       mtime: Date(timeIntervalSince1970: 6000))
        try transcript("p", "cli-keep", lines: [#"{"type":"summary","summary":"Keep"}"#],
                       mtime: Date(timeIntervalSince1970: 4000))
        try write(#"{"type":"session_meta","payload":{"id":"cx-arch"}}"# + "\n",
                  codex.appendingPathComponent("archived_sessions/rollout-arch.jsonl"),
                  mtime: Date(timeIntervalSince1970: 7000))

        XCTAssertEqual(catalog().all().map(\.sessionID), ["cli-keep"])
    }

    func test_sessionsOfTheSameTimeAreInOrderOfTheirIDs() throws {
        let sameTime = Date(timeIntervalSince1970: 5000)
        for id in ["a", "b", "c", "d"] {
            try transcript("p", id, lines: [#"{"type":"summary","summary":"\#(id)"}"#], mtime: sameTime)
        }
        var listing = catalog().listing()
        XCTAssertEqual(listing.next(2).map(\.sessionID), ["a", "b"])
        XCTAssertTrue(listing.hasMore)
        XCTAssertEqual(listing.next(2).map(\.sessionID), ["c", "d"])
        XCTAssertFalse(listing.hasMore)
    }
}

extension SessionCatalog {
    func all() -> [SessionSummary] {
        var listing = listing()
        return listing.next(1_000)
    }
}
