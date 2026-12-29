import CrossBarSeats
import CrossBarUsage
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit
@testable import CrossBarLink
@testable import CrossBarServer

/// The app's side with the real server. The accounts and the apps are made up, the folders are temporary, and nothing
/// is published.
@MainActor
final class LinkIntegrationTests: XCTestCase {
    private struct Answer {
        let status: Int
        let body: [String: Any]
    }

    private var session = URLSession.shared
    private var base = URL(fileURLWithPath: "/")

    private func send(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> Answer {
        var request = URLRequest(url: try XCTUnwrap(URL(string: path, relativeTo: base)))
        request.httpMethod = method
        if method != "GET" { request.setValue(base.absoluteString, forHTTPHeaderField: "Origin") }
        request.httpBody = try body.map { try JSONSerialization.data(withJSONObject: $0) }
        let (data, response) = try await session.data(for: request)
        return Answer(
            status: (response as? HTTPURLResponse)?.statusCode ?? 0,
            body: (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }

    /// Asks again until the answer is the one a phone waits for.
    private func poll(_ path: String, until isDone: ([String: Any]) -> Bool) async throws -> [String: Any] {
        for _ in 0..<200 {
            let answer = try await send("GET", path)
            if answer.status == 200, isDone(answer.body) { return answer.body }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("\(path) never got there")
        return [:]
    }

    private func change(_ app: String, to account: AccountKey, on mac: String, confirmed: Int? = nil) async throws -> [String: Any] {
        let id = UUID().uuidString.lowercased()
        var body: [String: Any] = ["mac": mac, "app": app, "account_id": account.rawValue]
        body["confirmed_sessions"] = confirmed
        let asked = try await send("PUT", "/api/v1/changes/\(id)", body)
        XCTAssertEqual(asked.status, 202, "\(asked.body)")
        return try await poll("/api/v1/changes/\(id)") { !["waiting", "running"].contains($0["state"] as? String) }
    }

    /// A folder that stands in for the built page, with every file it has to have.
    private func page() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LinkIntegrationTests-page-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("icons"), withIntermediateDirectories: true)
        for name in ["index.html", "app.js", "app.css", "manifest.json", "licenses.txt",
                     "icons/agentsmeter-180.png", "icons/agentsmeter-192.png", "icons/agentsmeter-512.png"] {
            try Data(name.utf8).write(to: folder.appendingPathComponent(name))
        }
        return folder
    }

    private func server(_ folder: URL, page: URL, timing: ServerTiming = ServerTiming()) -> LinkServer {
        LinkServer(make: { LocalServer(dataFolder: folder, page: page, usesPlaceholders: false, timing: timing, log: { _ in }) })
    }

    func testAPhoneReadsLimitsAndChangesAnAccount() async throws {
        let page = try page()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LinkIntegrationTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let tailscale = FakeTailscale()

        let work = AccountsFixture.Entry(kind: .claude, label: "Work", plan: "Max", used: (42, 31), windows: (18_000, 604_800))
        let home = AccountsFixture.Entry(kind: .claude, label: "Personal", used: (5, 12))
        let app = FakeSeat(.claudeApp, current: work.key, saved: [work.key, home.key])
        app.set { $0.runningSessions = 2 }
        let code = FakeSeat(.claudeCode, current: work.key, saved: [work.key, home.key])
        let fixture = try await AccountsFixture.make([work, home], seats: [app, code], link: { defaults in
            LinkStore(
                defaults: defaults, server: self.server(folder, page: page),
                publisher: PhonePublisher(commands: tailscale))
        }, in: self)
        let link = fixture.container.link
        addTeardownBlock { @MainActor in link.stop() }
        link.servesPhone = true
        link.start(macID: fixture.container.accountKeys.macID)
        try await waitUntil(timeout: .seconds(10)) { if case .working = link.address { true } else { false } }
        XCTAssertNil(link.problem)
        XCTAssertNil(link.historySince, "nothing was recorded before")

        // Pairing
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpAdditionalHeaders = ["User-Agent": "Test (iPhone)"]
        session = URLSession(configuration: configuration)
        base = try XCTUnwrap(tailscale.target.flatMap(URL.init(string:)))
        let loaded = try await session.data(from: base)
        XCTAssertEqual((loaded.1 as? HTTPURLResponse)?.statusCode, 200)
        let stranger = try await send("GET", "/api/v1/apps")
        XCTAssertEqual(stranger.status, 401)
        link.isAddingPhone = true
        link.createCode(for: .phone(canChange: false))
        try await waitUntil { link.code != nil }
        let paired = try await send("POST", "/api/v1/pair", ["code": try XCTUnwrap(link.code).code])
        XCTAssertEqual(paired.status, 200, "\(paired.body)")
        try await waitUntil { link.devices.count == 1 && link.ended == .used }
        XCTAssertEqual(link.devices[0].name, "iPhone")
        XCTAssertFalse(link.isAddingPhone)

        // Limits
        let limits = try await poll("/api/v1/limits?timezone=Asia/Seoul") { ($0["accounts"] as? [Any])?.count == 2 }
        let accounts = try XCTUnwrap(limits["accounts"] as? [[String: Any]])
        XCTAssertEqual(accounts.map { $0["display_name"] as? String }, ["Work", "Personal"])
        XCTAssertEqual(accounts[0]["account_id"] as? String, work.key.rawValue)
        XCTAssertEqual(accounts[0]["stale"] as? Bool, false)
        let resources = try XCTUnwrap(accounts[0]["resources"] as? [String: [String: Any]])
        XCTAssertEqual(resources["session"]?["used"] as? Double, 42)
        XCTAssertEqual(resources["weekly"]?["windowSeconds"] as? Int, 604_800)
        let history = try await send("GET", "/api/v1/limits/history?account_id=\(work.key.rawValue)&resource=weekly&timezone=Asia/Seoul")
        XCTAssertEqual((history.body["windows"] as? [[String: Any]])?.last?["percent"] as? Double, 31)
        let refresh = try await send("POST", "/api/v1/limits/refresh?timezone=Asia/Seoul")
        XCTAssertEqual(refresh.status, 202)
        XCTAssertEqual(refresh.body["refreshing"] as? Bool, true)
        _ = try await poll("/api/v1/limits?timezone=Asia/Seoul") { $0["refreshing"] as? Bool == false }

        // Changing
        let mac = fixture.container.accountKeys.macID.uuidString.lowercased()
        let refused = try await send("PUT", "/api/v1/changes/\(UUID().uuidString.lowercased())", ["mac": mac])
        XCTAssertEqual(refused.body["code"] as? String, "view_only")
        link.setCanChange(true, link.devices[0])
        try await waitUntil { link.devices.first?.canChange == true }
        let apps = try await poll("/api/v1/apps") { !(($0["macs"] as? [Any]) ?? []).isEmpty }
        XCTAssertEqual((apps["macs"] as? [[String: Any]])?.first?["id"] as? String, mac)

        let done = try await change("claudeCode", to: home.key, on: mac)
        XCTAssertEqual(done["state"] as? String, "done", "\(done)")
        XCTAssertEqual(code.now.changes, [home.key])
        let asks = try await change("claudeApp", to: home.key, on: mac)
        XCTAssertEqual(asks["state"] as? String, "needs_confirmation", "\(asks)")
        XCTAssertEqual(asks["sessions"] as? Int, 2)
        XCTAssertEqual(asks["message"] as? String, "Claude Desktop will quit and reopen. 2 Code sessions in it will stop.")
        XCTAssertEqual(app.now.changes, [])
        let confirmed = try await change("claudeApp", to: home.key, on: mac, confirmed: 2)
        XCTAssertEqual(confirmed["state"] as? String, "done", "\(confirmed)")
        XCTAssertEqual(app.now.changes, [home.key])

        // Removing the phone, and the end
        link.remove(link.devices[0])
        try await waitUntil { link.devices.isEmpty }
        let removed = try await send("GET", "/api/v1/apps")
        XCTAssertEqual(removed.status, 401)
        link.recordsHistory = true
        link.servesPhone = false
        try await waitUntil(timeout: .seconds(10)) { link.historySince != nil }
        for _ in 0..<100 {
            guard (try? await session.data(from: base)) != nil else { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("the server still answers")
    }

    /// What Tailscale does between two Macs: it takes the address of the main Mac to the server there.
    private struct Tunnel: MacTransport {
        let tailscale: FakeTailscale
        let session = MacURLSession()

        func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
            guard let target = tailscale.target, let url = request.url,
                  let there = URL(string: target + url.path() + (url.query().map { "?\($0)" } ?? "")) else { throw URLError(.cannotConnectToHost) }
            var request = request
            request.url = there
            return try await session.send(request)
        }
    }

    /// One request in each session, all at the same time.
    private struct SessionsCollector: UsageCollecting {
        let sessions: [String: Int]
        func collect(timeZone: TimeZone, parts _: Bool) async throws -> UsageCollection {
            let day = [20_814: sessions.sorted { $0.key < $1.key }.map { session, tokens in
                var part = UsagePart(start: 1_798_383_600, harness: .codex, model: "gpt-5.4", session: session)
                part.amount.requests = 1
                part.amount.tokens.input = tokens
                return part
            }]
            let report = UsageReport(rows: [], events: [], skipped: 0, timeZone: timeZone.identifier, updatedAt: Date())
                .adding([day], ownParts: [:])
            return UsageCollection(report: report, local: LocalUsage(parts: day))
        }
    }

    /// What Tailscale does between more Macs. One that is off is reached by nobody.
    private struct Net: MacTransport {
        let macs: [String: FakeTailscale]
        let session = MacURLSession()

        func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
            guard let url = request.url, let target = macs[url.host() ?? ""]?.target,
                  let there = URL(string: target + url.path() + (url.query().map { "?\($0)" } ?? "")) else { throw URLError(.cannotConnectToHost) }
            var request = request
            request.url = there
            return try await session.send(request)
        }
    }

    private func sql(_ statement: String, in folder: URL) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-cmd", ".timeout 5000", folder.appendingPathComponent("crossbar.db").path, statement]
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, statement)
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testTheHubMovesWithItsHistoryWhileOneMacIsOff() async throws {
        let page = try page()
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("LinkIntegrationTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let names = ["mini", "book", "studio"]
        let tailscales = Dictionary(uniqueKeysWithValues: names.map { ("\($0).example.ts.net", FakeTailscale(host: "\($0).example.ts.net")) })
        let work = AccountsFixture.Entry(kind: .claude, label: "Work", used: (42, 31))
        var containers: [String: AppContainer] = [:], links: [String: LinkStore] = [:], ids: [String: String] = [:]
        var defaults: [String: UserDefaults] = [:], storages: [String: MainMacStorage] = [:]
        let timing = ServerTiming(newsWithin: .milliseconds(250), macOnlineFor: 3, watchEvery: .milliseconds(250))
        func store(_ name: String, _ defaults: UserDefaults) -> LinkStore {
            let storage = storages[name] ?? MainMacStorage.memory(defaults)
            storages[name] = storage
            return LinkStore(
                defaults: defaults, server: server(root.appendingPathComponent(name), page: page, timing: timing),
                publisher: PhonePublisher(commands: tailscales["\(name).example.ts.net"]!), storage: storage,
                transport: Net(macs: tailscales), computerName: name)
        }
        for (index, name) in names.enumerated() {
            let container = try await AccountsFixture.make(
                [work], seats: [FakeSeat(.claudeCode, current: work.key, saved: [work.key])],
                usageHistory: UsageHistoryStore(collector: SessionsCollector(sessions: ["codex:\(name)": 10 * (index + 1)])),
                link: { defaults[name] = $0; return store(name, $0) }, in: self).container
            let link = container.link
            addTeardownBlock { @MainActor in link.stop() }
            link.start(macID: container.accountKeys.macID)
            (containers[name], links[name]) = (container, link)
            ids[name] = container.accountKeys.macID.uuidString.lowercased()
        }
        let (mini, book, studio) = (links["mini"]!, links["book"]!, links["studio"]!)

        // The first Mac that adds another one is the hub, and any of them can add the next.
        XCTAssertNil(mini.hubID)
        mini.addMac()
        try await waitUntil(timeout: .seconds(10)) { mini.macInvitation != nil }
        book.typedLink = mini.macInvitation!.link
        await book.connect()
        XCTAssertNil(book.connectFailure)
        try await waitUntil(timeout: .seconds(10)) { book.canManageMacs && mini.hubID == ids["mini"] && !mini.isAddingMac }
        book.addMac()
        try await waitUntil { book.macInvitation != nil }
        studio.typedLink = book.macInvitation!.link
        await studio.connect()
        XCTAssertNil(studio.connectFailure)
        try await waitUntil(timeout: .seconds(10)) { book.addedMac == "studio" && studio.otherMacs.count == 2 && mini.connectedMacs.count == 2 }
        XCTAssertFalse(book.isAddingMac)

        // Names, from every side
        studio.rename(ids["mini"], to: "Server")
        try await waitUntil { mini.ownName == "Server" && book.mainMacName == "Server" }
        mini.rename(ids["studio"], to: "Desk")
        try await waitUntil { studio.ownName == "Desk" && book.otherMacs.contains { $0.name == "Desk" } }
        book.rename(nil, to: "Travel")
        try await waitUntil { studio.otherMacs.contains { $0.name == "Travel" } && mini.otherMacs.contains { $0.name == "Travel" } }

        // A long history, and a phone that is not copied
        let miniData = root.appendingPathComponent("mini"), bookData = root.appendingPathComponent("book")
        mini.servesPhone = true
        try await waitUntil(timeout: .seconds(20)) { mini.isReady && book.mainMacStatus == .connected && studio.mainMacStatus == .connected }
        _ = try sql("""
        INSERT INTO series(account, resource, mac) VALUES ('claude:old', 'weekly', '\(ids["mini"]!)');
        WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20000)
        INSERT INTO sample(series, fetched_at, used, limit_value)
        SELECT (SELECT id FROM series WHERE account = 'claude:old'), 1700000000 + i * 60, i % 100, 100 FROM n;
        """, in: miniData)
        for container in containers.values { await container.usageHistory.refresh() }
        try await waitUntil(timeout: .seconds(10)) { mini.known.usage.macs.count == 2 && book.known.usage.macs.count == 2 }

        // One is off while the hub moves.
        studio.stop()
        try await waitUntil(timeout: .seconds(10)) { mini.otherMacs.first { $0.id == ids["studio"] }?.isOnline == false }
        mini.moveHub(to: ids["studio"]!)
        try await waitUntil { mini.hubMove?.problem != nil }
        // Without Tailscale nothing changes.
        let bookTailscale = tailscales["book.example.ts.net"]!
        bookTailscale.set(status: #"{"BackendState":"Stopped"}"#)
        mini.moveHub(to: ids["book"]!)
        try await waitUntil(timeout: .seconds(20)) { book.hubMove?.problem == "Turn on Tailscale on that Mac." && book.takeover.phase == .idle }
        XCTAssertEqual(book.hubID, ids["mini"])
        XCTAssertFalse(book.servesMacs)
        XCTAssertEqual(book.mainMacStatus, .connected)
        bookTailscale.set(status: FakeTailscale.running.replacingOccurrences(of: "test-mac", with: "book"))
        mini.moveHub(to: ids["book"]!)
        try await waitUntil(timeout: .seconds(60)) { book.hubID == ids["book"] && mini.hubID == ids["book"] && mini.mainMacStatus == .connected }
        XCTAssertTrue(book.servesMacs && book.servesPhone)
        XCTAssertFalse(mini.servesMacs || mini.servesPhone)
        XCTAssertTrue(mini.forwards)
        XCTAssertEqual(mini.mainMacName, "Travel")
        try await waitUntil(timeout: .seconds(20)) { book.takeover.phase == .idle && book.otherMacs.contains { $0.name == "Server" && $0.isOnline } }
        let old = "SELECT count(*), sum(used) FROM sample JOIN series ON id = series WHERE account = 'claude:old'"
        XCTAssertEqual(try sql(old, in: bookData), try sql(old, in: miniData))
        XCTAssertEqual(try sql("SELECT count(*) FROM device WHERE mac IS NOT NULL", in: bookData), "2")
        XCTAssertEqual(try sql("SELECT count(*) FROM moved WHERE token IS NULL", in: miniData), "1")
        try await waitUntil(timeout: .seconds(10)) { book.known.usage.macs.count == 2 && mini.known.usage.macs.count == 2 }

        // The one that was off finds the new hub by itself, also when the first try is long after.
        let late = store("studio", defaults["studio"]!)
        addTeardownBlock { @MainActor in late.stop() }
        late.start(macID: UUID(uuidString: ids["studio"]!)!)
        try await waitUntil(timeout: .seconds(20)) { late.mainMacStatus == .connected && late.hubID == ids["book"] }
        XCTAssertEqual(late.ownName, "Desk")
        // Nobody needs the way there any more.
        try await waitUntil(timeout: .seconds(20)) { !mini.forwards }

        // And back again.
        try await waitUntil(timeout: .seconds(20)) { mini.canManageMacs && mini.otherMacs.allSatisfy(\.isOnline) }
        mini.moveHub(to: ids["mini"]!)
        try await waitUntil(timeout: .seconds(60)) { mini.hubID == ids["mini"] && book.hubID == ids["mini"] && late.hubID == ids["mini"] }
        try await waitUntil(timeout: .seconds(20)) { book.mainMacStatus == .connected && late.mainMacStatus == .connected }
        try await waitUntil(timeout: .seconds(20)) { !book.forwards }
        XCTAssertEqual(mini.connectedMacs.count, 2)
        XCTAssertEqual(try sql(old, in: miniData), try sql(old, in: bookData))
    }

    func testTwoMacsSeeAndChangeEachOther() async throws {
        let page = try page()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LinkIntegrationTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let tailscale = FakeTailscale()
        let work = AccountsFixture.Entry(kind: .claude, label: "Work", used: (42, 31))
        let home = AccountsFixture.Entry(kind: .claude, label: "Personal", used: (5, 12))
        let team = AccountsFixture.Entry(kind: .codex, label: "Team", used: (10, 20))

        let miniCode = FakeSeat(.claudeCode, current: work.key, saved: [work.key, home.key])
        func usage(_ sessions: [String: Int]) -> UsageHistoryStore {
            UsageHistoryStore(collector: SessionsCollector(sessions: sessions))
        }
        let (miniFiles, bookFiles) = (CodexSessions(in: self), CodexSessions(in: self))
        try miniFiles.write("on-mini", at: 5_000)
        for n in 0..<130 { try bookFiles.write("on-book\(n)", at: 10_000 - n) }
        let mini = try await AccountsFixture.make([work, home], seats: [miniCode], usageHistory: usage(["codex:a": 1, "codex:b": 1_010]), link: { defaults in
            LinkStore(defaults: defaults, server: self.server(folder, page: page), publisher: PhonePublisher(commands: tailscale))
        }, sessionList: miniFiles.list(), in: self).container
        let bookApp = FakeSeat(.claudeApp, current: work.key, saved: [work.key, home.key])
        bookApp.set { $0.runningSessions = 2 }
        let bookCodex = FakeSeat(.codex, current: team.key, saved: [team.key])
        let book = try await AccountsFixture.make([work, team], seats: [bookApp, bookCodex],
                                                  usageHistory: usage(["codex:a": 1, "codex:c": 100]), link: { defaults in
                                                      LinkStore(defaults: defaults, transport: Tunnel(tailscale: tailscale))
                                                  }, sessionList: bookFiles.list(), in: self).container
        addTeardownBlock { @MainActor in
            book.link.stop()
            mini.link.stop()
        }
        mini.link.start(macID: mini.accountKeys.macID)
        mini.link.servesMacs = true
        book.link.start(macID: book.accountKeys.macID)
        let (miniID, bookID) = (mini.accountKeys.macID.uuidString.lowercased(), book.accountKeys.macID.uuidString.lowercased())
        try await waitUntil(timeout: .seconds(10)) { if case .working = mini.link.address { true } else { false } }

        // Connecting
        mini.link.createCode(for: .mac)
        try await waitUntil { mini.link.pairingLink != nil }
        book.link.typedLink = try XCTUnwrap(mini.link.pairingLink)
        await book.link.connect()
        XCTAssertNil(book.link.connectFailure)
        try await waitUntil { mini.link.connectedMacs.count == 1 && mini.link.ended == .used }
        try await waitUntil { book.link.otherMacs.first?.apps.isEmpty == false && mini.link.otherMacs.first?.apps.isEmpty == false }
        XCTAssertEqual(book.link.mainMacStatus, .connected)
        XCTAssertEqual(book.link.otherMacs.map(\.id), [miniID])
        XCTAssertEqual(mini.link.otherMacs.map(\.id), [bookID])
        XCTAssertEqual(mini.link.otherMacs.first?.isOnline, true)
        XCTAssertEqual(mini.link.otherMacs.first?.names[team.key], "Team")

        // Usage: a session that both have counts once.
        func tokens(_ container: AppContainer) -> [Int] { container.usageHistory.report.rows.map(\.tokens.total) }
        await mini.usageHistory.refresh()
        await book.usageHistory.refresh()
        try await waitUntil { tokens(mini) == [1_111] && tokens(book) == [1_111] }
        XCTAssertEqual(book.usageHistory.otherMacs.map(\.id), [miniID])
        XCTAssertEqual(mini.usageHistory.otherMacs.map(\.id), [bookID])
        XCTAssertFalse(mini.usageHistory.otherMacs[0].name.isEmpty)
        mini.usageHistory.scope = .mac(bookID)
        await mini.usageHistory.combined()
        XCTAssertEqual(tokens(mini), [101])

        // Sessions: the newest at first, and more when someone gets that far.
        try await waitUntil { mini.sessionList.sessions.count == 100 && book.sessionList.hasOtherDevices }
        XCTAssertTrue(mini.sessionList.sessions.allSatisfy { $0.device?.id == bookID })
        while mini.sessionList.hasMore { await mini.sessionList.loadMore() }
        XCTAssertEqual(mini.sessionList.sessions.count, 131)
        XCTAssertEqual(mini.sessionList.sessions.last?.sessionID, "on-mini")
        while book.sessionList.hasMore { await book.sessionList.loadMore() }
        XCTAssertEqual(book.sessionList.sessions.last?.device?.id, miniID)

        // From the other Mac to the main one
        let code = OtherMacSeat(mac: miniID, app: .claudeCode)
        book.link.change(code, to: home.key)
        try await waitUntil { miniCode.now.changes == [home.key] && book.link.changesElsewhere.isEmpty }
        try await waitUntil { book.link.otherMacs.first?.apps.first?.current == [home.key] }

        // And back, with a question
        let app = OtherMacSeat(mac: bookID, app: .claudeApp)
        mini.link.change(app, to: home.key)
        try await waitUntil { mini.link.changesElsewhere[app]?.question != nil }
        XCTAssertEqual(mini.link.changesElsewhere[app]?.question?.sessions, 2)
        XCTAssertEqual(bookApp.now.changes, [])
        mini.link.change(app, to: home.key, confirmedSessions: 2)
        try await waitUntil { bookApp.now.changes == [home.key] && mini.link.changesElsewhere.isEmpty }
        try await waitUntil { mini.link.otherMacs.first?.apps.first { $0.app == .claudeApp }?.current == [home.key] }

        // An account it isn't signed in to there
        mini.link.change(OtherMacSeat(mac: bookID, app: .codex), to: AccountKey(rawValue: "codex:stranger"))
        try await waitUntil { mini.link.changesElsewhere.values.first?.failure != nil }

        // The main Mac's server starts over: the other one comes back by itself and tells everything again.
        mini.link.recordsHistory = true
        mini.link.servesMacs = false
        try await waitUntil(timeout: .seconds(10)) { book.link.mainMacStatus != .connected }
        XCTAssertEqual(book.link.otherMacs.first?.isOnline, false)
        mini.link.servesMacs = true
        try await waitUntil(timeout: .seconds(20)) { book.link.mainMacStatus == .connected && mini.link.otherMacs.first?.apps.count == 2 }

        // Removed
        mini.link.remove(try XCTUnwrap(mini.link.connectedMacs.first))
        try await waitUntil(timeout: .seconds(10)) { book.link.mainMacStatus == .removed }
        XCTAssertTrue(mini.link.otherMacs.isEmpty)
        try await waitUntil { tokens(mini) == [1_011] }
        try await waitUntil { mini.sessionList.sessions.map(\.sessionID) == ["on-mini"] }
        book.link.disconnect()
        XCTAssertEqual(tokens(book), [101])
        XCTAssertFalse(book.sessionList.hasOtherDevices)
        XCTAssertNil(book.link.mainMacName)
    }
}
