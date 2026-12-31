import CrossBarSeats
import CrossBarUsage
import os
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit
@testable import CrossBarLink

@MainActor
final class LinkBridgeTests: XCTestCase {
    func testReorderAndUndoSendLimitsWithoutARefresh() async throws {
        let test = try await make()
        let layout = test.fixture.container.layout
        let ids = test.fixture.cardIDs
        XCTAssertTrue(layout.reorderCard(dragged: ids[1], target: ids[0]))
        try await waitUntil { test.server.types.count { $0 == "limits" } >= 2 }
        XCTAssertEqual(accounts(test.server.last("limits")).first?["name"] as? String, "Personal")
        XCTAssertTrue(layout.undo())
        try await waitUntil { test.server.types.count { $0 == "limits" } >= 3 }
        XCTAssertEqual(accounts(test.server.last("limits")).first?["name"] as? String, "Work")
    }

    private typealias Entry = AccountsFixture.Entry
    private let work = Entry(kind: .claude, label: "Work", plan: "Max", used: (42, 31))
    private let home = Entry(kind: .claude, label: "Personal", used: nil, problem: "Sign in as someone@example.com again.")
    private let codex = Entry(kind: .codex, label: "Team", used: (10, 20))

    private struct CostCollector: UsageCollecting {
        let costs: [String: [Int: Double]]
        var parts: @Sendable () -> [Int: [UsagePart]] = { [:] }
        func collect(timeZone: TimeZone, parts _: Bool) async throws -> UsageCollection {
            UsageCollection(
                report: UsageReport(rows: [], events: [], skipped: 0, timeZone: timeZone.identifier, updatedAt: Date()),
                local: LocalUsage(tenMinuteCosts: costs, parts: parts()))
        }
    }

    private struct Running {
        let fixture: AccountsFixture
        let servers: FakeServers
        let seats: [FakeSeat]
        var server: FakeServer { servers.current! }
        @MainActor var link: LinkStore { fixture.container.link }
    }

    private func make(_ entries: [Entry]? = nil, costs: [String: [Int: Double]] = [:], parts: @escaping @Sendable () -> [Int: [UsagePart]] = { [:] },
                      gate: HeldResponse? = nil, sessionList: SessionListStore? = nil) async throws -> Running {
        let servers = FakeServers()
        let both: Set = [work.key, home.key]
        let seats = [
            FakeSeat(.claudeApp, current: work.key, saved: both), FakeSeat(.claudeCode, current: work.key, saved: both, gate: gate),
            FakeSeat(.codex, current: codex.key, saved: [codex.key])
        ]
        let fixture = try await AccountsFixture.make(
            entries ?? [work, home, codex], seats: seats, usageHistory: UsageHistoryStore(collector: CostCollector(costs: costs, parts: parts)),
            link: { servers.store($0) }, sessionList: sessionList, in: self)
        let link = fixture.container.link
        addTeardownBlock { @MainActor in link.stop() }
        link.recordsHistory = true
        link.start(macID: fixture.container.accountKeys.macID)
        try await waitUntil { servers.current?.types.contains("seats") == true }
        return Running(fixture: fixture, servers: servers, seats: seats)
    }

    private func accounts(_ message: [String: Any]?) -> [[String: Any]] { message?["accounts"] as? [[String: Any]] ?? [] }

    private func request(_ id: String, _ rest: String, expiresIn seconds: Int = 30) -> String {
        #"{"type":"request","id":"\#(id)","expires_at":\#(Int(Date().timeIntervalSince1970) + seconds),\#(rest)}"#
    }

    private func change(_ app: String, _ account: AccountKey, confirmed: Int? = nil) -> String {
        #""kind":"change","app":"\#(app)","account":"\#(account.rawValue)""# + (confirmed.map { #","confirmed_sessions":\#($0)"# } ?? "")
    }

    // MARK: Sending

    func testAReadyServerIsToldEverything() async throws {
        let test = try await make()
        XCTAssertEqual(test.server.types, ["hello", "guest_views", "limits", "seats"], "costs go out once the history was read")
        let accounts = accounts(test.server.last("limits"))
        XCTAssertEqual(accounts.map { $0["name"] as? String }, ["Work", "Personal", "Team"])
        XCTAssertEqual(accounts.map { $0["provider_name"] as? String }, ["Claude", "Claude", "ChatGPT"])
        XCTAssertEqual(accounts[0]["key"] as? String, work.key.rawValue)
        XCTAssertEqual(accounts[0]["plan"] as? String, "Max")
        let snapshot = try XCTUnwrap(test.fixture.container.limitsStore.snapshots[test.fixture.cardIDs[0]])
        XCTAssertEqual(accounts[0]["fetched_at"] as? Int, Int(snapshot.refreshedAt.timeIntervalSince1970))
        XCTAssertEqual(accounts[0]["expires_at"] as? Int, Int(snapshot.staleAt(refreshInterval: 300).timeIntervalSince1970))
        let resources = try XCTUnwrap(accounts[0]["resources"] as? [String: [String: Any]])
        XCTAssertEqual(resources["session"]?["used"] as? Double, 42)
        XCTAssertEqual(resources["weekly"]?["limit"] as? Double, 100)

        XCTAssertNil(accounts[1]["fetched_at"], "it was never read")
        XCTAssertEqual(accounts[1]["problem"] as? String, "Sign in as an account again.")
        XCTAssertEqual((accounts[1]["resources"] as? [String: Any])?.count, 0)

        let apps = try XCTUnwrap(test.server.last("seats")?["apps"] as? [[String: Any]])
        XCTAssertEqual(apps.map { $0["app"] as? String }, ["claudeApp", "claudeCode", "codex"])
        XCTAssertEqual(apps[0]["current"] as? [String], [work.key.rawValue])
        XCTAssertNil(test.server.last("seats")?["busy"])
    }

    func testNoMessageNamesAnAddress() async throws {
        let stranger = AccountKey(provider: "claude", identity: "stranger/org")
        let test = try await make()
        for seat in test.seats {
            seat.set {
                $0.current = [stranger]
                $0.addresses = [stranger: "stranger@example.com"]
                $0.problem = "stranger@example.com has to sign in."
                $0.failure = "stranger@example.com is still there."
            }
        }
        await test.fixture.container.seats.refresh()
        try await waitUntil { test.fixture.container.seats.addresses[stranger] != nil }
        test.server.say(request("1", change("claudeCode", work.key)))
        test.server.say(request("2", change("claudeApp", stranger, confirmed: 0)))
        test.server.say(request("3", #""kind":"refresh""#))
        try await waitUntil { test.server.types.filter { $0 == "result" }.count == 3 }
        XCTAssertFalse(test.server.lines.contains { $0.contains("@") }, "\(test.server.lines.filter { $0.contains("@") })")
    }

    func testABurstOfChangesIsOneMessage() async throws {
        let test = try await make()
        test.server.forget()
        let store = test.fixture.container.limitsStore
        for id in test.fixture.cardIDs { _ = await store.refresh(cardID: id, force: true) }
        try await waitUntil { !test.server.types.isEmpty }
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(test.server.types, ["limits"])

        test.server.forget()
        test.fixture.container.accounts.rename(test.fixture.container.accounts.accounts[0].id, to: "Office")
        try await waitUntil { self.accounts(test.server.last("limits")).first?["name"] as? String == "Office" }
    }

    func testAnAccountWithoutAKeyIsLeftOutAndOneAddedTwiceCountsOnce() async throws {
        // Two cards of one identity share a key.
        let test = try await make([work, codex, work])
        XCTAssertEqual(accounts(test.server.last("limits")).map { $0["key"] as? String }, [work.key.rawValue, codex.key.rawValue])
        let store = test.fixture.container.limitsStore
        let cards = [test.fixture.cardIDs[0], test.fixture.cardIDs[2]]
        for newest in cards {
            for card in cards {
                store.snapshots[card]?.plan = card
                store.snapshots[card]?.refreshedAt = Date().addingTimeInterval(card == newest ? 0 : -60)
            }
            test.server.forget()
            store.didChange?()
            try await waitUntil { test.server.last("limits") != nil }
            XCTAssertEqual(accounts(test.server.last("limits")).map { $0["plan"] as? String }, [newest, nil], "the one read last")
        }

        test.server.forget()
        await test.fixture.container.accountKeys.update([], vault: InMemoryCredentialVault(), identities: [:])
        try await waitUntil { test.server.last("limits") != nil }
        XCTAssertEqual(accounts(test.server.last("limits")).count, 0)
    }

    /// An app can still be signed in to it, and is shown with its name.
    func testAPausedAccountIsOnlyAName() async throws {
        let test = try await make()
        let store = test.fixture.container.accounts
        test.server.forget()
        store.setEnabled(false, for: store.accounts[0].id)
        try await waitUntil { test.server.last("limits") != nil }
        let accounts = accounts(test.server.last("limits"))
        XCTAssertEqual(accounts.map { $0["name"] as? String }, ["Work", "Personal", "Team"])
        XCTAssertNil(accounts[0]["fetched_at"])
        XCTAssertNil(accounts[0]["plan"])
        XCTAssertEqual((accounts[0]["resources"] as? [String: Any])?.count, 0)
    }

    func testCostsGoOutWhenTheyChanged() async throws {
        let test = try await make(costs: ["claude": [1_798_340_400: 1.02, 1_798_339_800: 0.4125], "grok": [1_798_339_800: 9]])
        await test.fixture.container.usageHistory.refresh()
        let costs = try XCTUnwrap(test.server.last("costs")?["costs"] as? [String: [[Double]]])
        XCTAssertEqual(costs, ["claude": [[1_798_339_800, 0.4125], [1_798_340_400, 1.02]], "codex": [], "antigravity": [], "antigravityOther": []])
        await test.fixture.container.usageHistory.refresh()
        XCTAssertEqual(test.server.types.filter { $0 == "costs" }.count, 1)

        // A server that starts over knows nothing.
        test.server.end()
        try await waitUntil(timeout: .seconds(5)) { test.servers.all.count == 2 && test.server.types.contains("costs") }
        XCTAssertEqual(test.server.types.sorted(), ["costs", "guest_views", "hello", "limits", "seats", "usage"])
    }

    private nonisolated static func used(_ tokens: Int, _ session: String) -> [UsagePart] {
        var part = UsagePart(start: Int(Date().timeIntervalSince1970) / 900 * 900, harness: .codex, model: "gpt-5.4", session: session)
        part.amount.requests = 1
        part.amount.tokens.input = tokens
        return [part]
    }

    func testOnlyTheDaysThatChangedGoOut() async throws {
        let days = OSAllocatedUnfairLock(initialState: [1: Self.used(1, "codex:a"), 2: Self.used(2, "codex:a"), 3: Self.used(3, "codex:a")])
        let test = try await make(parts: { days.withLock { $0 } })
        let history = test.fixture.container.usageHistory
        func sent() -> [Int]? { (test.server.last("usage")?["days"] as? [[Any]])?.compactMap { $0.first as? Int } }
        await history.refresh()
        XCTAssertEqual(sent(), [1, 2, 3])
        await history.refresh()
        XCTAssertEqual(test.server.types.filter { $0 == "usage" }.count, 1)
        days.withLock { $0 = [2: $0[2]!, 3: Self.used(4, "codex:a")] }
        await history.refresh()
        XCTAssertEqual(sent(), [3])
        XCTAssertEqual(test.server.last("usage")?["all_days"] as? [Int], [2, 3])
    }

    func testTheUsageOfAnotherMacGetsItsName() async throws {
        let test = try await make()
        let history = test.fixture.container.usageHistory
        await history.refresh()
        test.link.servesMacs = true
        try await waitUntil { test.servers.all.count == 2 && test.server.types.contains("seats") }
        let now = Int(Date().timeIntervalSince1970) / 900 * 900
        test.server.say(#"{"type":"usage","revision":"s.1","is_all":true,"is_last":true,"days":[{"mac":"m2","day":1,"parts":[[\#(now),"codex","m","codex:a",1,7,0,0,0,0.5,1,7]]}]}"#)
        try await waitUntil { history.otherMacs.map(\.name) == ["Other Mac"] }
        test.server.say(#"{"type":"macs","macs":[{"id":"m2","name":"Mac mini","online":true,"apps":[],"names":{}}],"changes":[]}"#)
        try await waitUntil { history.otherMacs.map(\.name) == ["Mac mini"] }
        await history.combined()
        XCTAssertEqual(history.report.rows.map(\.tokens.total), [7])
    }

    func testTitlesOfSessionsGoOutOnlyWhenAnotherMacCanConnect() async throws {
        let files = CodexSessions(in: self)
        for n in 0..<150 { try files.write("s\(n)", at: 1_000 + n) }
        let test = try await make(sessionList: files.list())
        let history = test.fixture.container.usageHistory
        await history.refresh()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(test.server.types.contains("sessions"))

        test.link.servesMacs = true
        try await waitUntil { test.server.types.contains("sessions") }
        func groups() -> [[Any]] { test.server.last("sessions")?["days"] as? [[Any]] ?? [] }
        func titles() -> [String] { groups().flatMap { ($0.last as? [[Any]] ?? []).compactMap { $0[2] as? String } } }
        XCTAssertEqual(titles().count, 100)
        XCTAssertTrue(titles().contains("Title s149"))
        XCTAssertFalse(titles().contains("Title s49"))

        // One session went on, and only those beside it go out again.
        try files.write("s149", at: 9_000)
        await history.refresh()
        try await waitUntil { test.server.types.filter { $0 == "sessions" }.count == 2 }
        XCTAssertEqual(groups().count, 1)

        test.server.say(#"{"type":"sessions_wanted","count":200}"#)
        try await waitUntil { test.server.types.filter { $0 == "sessions" }.count == 3 }
        XCTAssertTrue(titles().contains("Title s0"))

        // Fewer are wanted only when nobody asks for more again soon.
        test.server.say(#"{"type":"sessions_wanted","count":100}"#)
        test.server.say(#"{"type":"sessions_wanted","count":200}"#)
        test.link.sessionsKeptFor = .milliseconds(200)
        test.server.say(#"{"type":"sessions_wanted","count":100}"#)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(test.link.sessionsWanted, 200)
        try await waitUntil { test.server.types.filter { $0 == "sessions" }.count == 4 }
        XCTAssertFalse(titles().contains("Title s0"))
        XCTAssertEqual(test.link.sessionsWanted, 100)

        // And this Mac shows those of another one.
        let list = test.fixture.container.sessionList
        test.server.say(#"{"type":"macs","macs":[{"id":"m2","name":"Mac mini","online":true,"apps":[],"names":{}}],"changes":[]}"#)
        test.server.say(#"{"type":"sessions","revision":"s.1","is_all":true,"is_last":true,"days":[{"mac":"m2","day":1,"parts":[["codex","x","There","/work",99999,true]]}]}"#)
        try await waitUntil { list.sessions.first?.title == "There" }
        XCTAssertEqual(list.sessions.first?.device?.name, "Mac mini")
        XCTAssertEqual(list.sessions.first?.isRunning, true)
        test.server.say(#"{"type":"macs","macs":[{"id":"m2","name":"Mac mini","online":false,"last_seen_at":1,"apps":[],"names":{}}],"changes":[]}"#)
        try await waitUntil { list.sessions.first?.isRunning == false }
        test.link.servesMacs = false
        try await waitUntil { list.sessions.first?.device == nil }
    }

    // MARK: Requests

    func testARefreshReadsEveryAccountAndSaysSoLast() async throws {
        let test = try await make()
        test.server.forget()
        let before = test.seats[0].now.inspections
        test.server.say(request("r", #""kind":"refresh""#))
        try await waitUntil { test.server.last("result") != nil }
        XCTAssertEqual(test.server.types.first, "started")
        XCTAssertEqual(test.server.types.suffix(3), ["limits", "seats", "result"])
        XCTAssertEqual(test.server.last("result")?["status"] as? String, "done")
        XCTAssertGreaterThan(test.seats[0].now.inspections, before)
    }

    func testAChangeEndsWithTheNewStateBeforeTheResult() async throws {
        let gate = HeldResponse()
        let test = try await make(gate: gate)
        test.server.forget()
        test.server.say(request("c", change("claudeCode", home.key)))
        await gate.waitUntilHeld()
        try await waitUntil { (test.server.last("seats")?["busy"] as? [String: String]) == ["app": "claudeCode", "account": self.home.key.rawValue] }
        XCTAssertEqual(test.server.types.first, "started")
        await gate.release()
        try await waitUntil { test.server.last("result") != nil }
        XCTAssertEqual(test.server.last("result")?["status"] as? String, "done")
        let types = test.server.types
        XCTAssertEqual(types[types.count - 2], "seats")
        let apps = try XCTUnwrap(test.server.last("seats")?["apps"] as? [[String: Any]])
        XCTAssertEqual(apps[1]["current"] as? [String], [home.key.rawValue])
        XCTAssertNil(test.server.last("seats")?["busy"])
    }

    func testAnAppThatQuitsIsConfirmedInTheWordsOfThePanel() async throws {
        let test = try await make()
        test.seats[0].set { $0.runningSessions = 2 }
        test.server.say(request("c", change("claudeApp", home.key)))
        try await waitUntil { test.server.last("result") != nil }
        XCTAssertEqual(test.server.last("result") as NSDictionary?, [
            "type": "result", "id": "c", "status": "needs_confirmation", "sessions": 2, "title": "Change Claude Desktop to Personal?",
            "message": "Claude Desktop will quit and reopen. 2 Code sessions in it will stop.", "confirm": "Quit and Reopen"
        ])
        test.server.say(request("d", change("claudeApp", home.key, confirmed: 2)))
        try await waitUntil { test.server.last("result")?["id"] as? String == "d" }
        XCTAssertEqual(test.server.last("result")?["status"] as? String, "done")
        XCTAssertEqual(test.seats[0].now.changes, [home.key])
    }

    func testARequestRunsOnceAndNotAfterItsTime() async throws {
        let test = try await make()
        test.server.forget()
        test.server.say(request("late", change("claudeCode", home.key), expiresIn: 0))
        test.server.say(request("once", change("claudeCode", home.key)))
        try await waitUntil { test.server.last("result") != nil }
        test.server.say(request("once", change("claudeCode", work.key)))
        try await waitUntil { test.server.types.filter { $0 == "result" }.count == 2 }
        XCTAssertEqual(test.seats[1].now.changes, [home.key])
        XCTAssertEqual(test.server.types.filter { $0 == "started" }.count, 1)
        XCTAssertFalse(test.server.lines.contains { $0.contains("late") })
    }
}
