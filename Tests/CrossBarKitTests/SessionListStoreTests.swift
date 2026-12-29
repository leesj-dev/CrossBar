import CrossBarLink
import CrossBarSessions
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class SessionListStoreTests: XCTestCase {
    private let mini = SessionDevice(id: "m2", name: "Mac mini")

    private func other(_ ids: [(String, Int)], isOnline: Bool = true, isRunning: Bool = false) -> OtherMacSessions {
        OtherMacSessions(isOnline: isOnline, told: ids.count, sessions: ids.compactMap { id, time in
            LinkSession(tool: "codex", id: id, title: id, folder: nil, lastActivity: time, isRunning: isRunning)
                .summary(on: mini, isOnline: isOnline)
        })
    }

    func testTheSessionsOfAnotherMacAreAmongThoseOfThisOne() async throws {
        let files = CodexSessions(in: self)
        for (id, time) in [("a", 1_000), ("b", 3_000), ("both", 2_000)] { try files.write(id, at: time) }
        let list = files.list()
        list.setOtherMacs([other([("x", 2_500), ("both", 4_000), ("y", 500)])])
        XCTAssertTrue(list.sessions.isEmpty, "nothing was read yet")
        await list.reload()
        XCTAssertEqual(list.sessions.map(\.sessionID), ["both", "b", "x", "a", "y"])
        XCTAssertEqual(list.sessions.map { $0.device?.name }, ["Mac mini", nil, "Mac mini", nil, "Mac mini"], "where it was used last")
        XCTAssertTrue(list.hasOtherDevices)
        XCTAssertFalse(list.hasMore)
        list.setOtherMacs([])
        XCTAssertEqual(list.sessions.map(\.sessionID), ["b", "both", "a"])
        XCTAssertFalse(list.hasOtherDevices)
    }

    private func session(_ id: String, _ title: String, at time: Int, on device: SessionDevice? = nil, host: String? = nil,
                         isRunning: Bool = false) -> SessionSummary {
        SessionSummary(tool: .claudeCode, sessionID: id, title: title, projectPath: nil, lastActivity: Date(timeIntervalSince1970: TimeInterval(time)),
                       isRunning: isRunning, device: device, host: host)
    }

    func testASessionOverSSHIsOnItsHost() {
        // As the Mac that started it sees it, whose record is always a little newer.
        let there = SessionSummary.joined([
            session("a", "Its title", at: 20, host: "macmini"), session("b", "Older", at: 5, host: "macmini"),
            session("c", "Server", at: 3, host: "me@box"), session("a", "First words", at: 10, on: mini, isRunning: true)
        ])
        XCTAssertEqual(there.map(\.title), ["Its title", "Older", "Server"])
        XCTAssertEqual(there.map { $0.device?.name }, ["Mac mini", "Mac mini", "box"], "the host name stands for that Mac")
        XCTAssertEqual(there[0].lastActivity, Date(timeIntervalSince1970: 20))
        XCTAssertTrue(there[0].isRunning)

        // As the host sees it.
        let book = SessionDevice(id: "m1", name: "MacBook")
        let here = SessionSummary.joined([
            session("a", "First words", at: 10), session("a", "Its title", at: 20, on: book, host: "macmini"),
            session("c", "Server", at: 3, on: book, host: "me@box")
        ])
        XCTAssertEqual(here.map(\.title), ["Its title", "Server"])
        XCTAssertEqual(here.map { $0.device?.name }, [nil, "box"])
    }

    func testRowsInFoldedGroupsAreNotShownRows() {
        let sessions = [("a", SessionTool.codex, "/w/one"), ("b", .codex, "/w/two"), ("c", .grok, "/w/two")].map { id, tool, path in
            SessionSummary(tool: tool, sessionID: id, title: id, projectPath: path,
                           lastActivity: Date(timeIntervalSince1970: 1), isRunning: false)
        }
        let nodes = SessionGrouper.group(sessions: sessions, options: SessionsViewOptions(groupByProject: true, groupByProvider: true),
                                         folderNames: [:])
        func shown(_ collapsed: Set<String>) -> Int { SessionListLine.lines(of: nodes, collapsed: collapsed).count }
        XCTAssertEqual(shown([]), 8, "three sessions, two projects and their three providers")
        XCTAssertEqual(shown(["proj:two"]), 4)
        XCTAssertEqual(shown(["proj:two/prov:codex"]), 7, "the group of another project is another group")
        XCTAssertEqual(shown(["proj:one", "proj:two"]), 2)
        let lines = SessionListLine.lines(of: nodes, collapsed: ["proj:one"])
        XCTAssertEqual(lines.map(\.depth), [0, 0, 1, 2, 1, 2])
        XCTAssertEqual(Set(lines.map(\.id)).count, lines.count)
    }

    func testTheGroupsNestInTheUsersOrder() {
        var order = SessionGroupOrder.standard
        XCTAssertEqual(order.groupings, [.device, .project, .provider])
        XCTAssertTrue(order.move("provider", to: "device"))
        XCTAssertFalse(order.move("provider", to: "provider"))
        XCTAssertEqual(order.rawValue, "provider,device,project")
        XCTAssertEqual(SessionGroupOrder(rawValue: "provider,tool,provider").groupings, [.provider, .device, .project],
                       "whatever was saved, every grouping is there once")

        let sessions = [("a", SessionTool.codex, "/w/one"), ("b", .grok, "/w/one"), ("c", .codex, "/w/two")].map { id, tool, path in
            SessionSummary(tool: tool, sessionID: id, title: id, projectPath: path,
                           lastActivity: Date(timeIntervalSince1970: 1), isRunning: false)
        }
        let nodes = SessionGrouper.group(
            sessions: sessions, options: SessionsViewOptions(groupByProject: true, groupByProvider: true, groupOrder: order), folderNames: [:])
        XCTAssertEqual(nodes.map(\.kind), [.provider(.codex), .provider(.grok)])
        XCTAssertEqual(nodes[0].children.map(\.title), ["one", "two"])
    }

    func testNobodyKnowsWhatRunsOnAMacThatIsOff() {
        XCTAssertEqual(other([("x", 1)], isRunning: true).sessions.map(\.isRunning), [true])
        XCTAssertEqual(other([("x", 1)], isOnline: false, isRunning: true).sessions.map(\.isRunning), [false])
        let unknown = LinkSession(tool: "newtool", id: "x", title: "", folder: nil, lastActivity: 1, isRunning: false)
        XCTAssertNil(unknown.summary(on: mini, isOnline: true))
    }

    /// It told as many as it was asked for, so it has more, though one of them can't be shown here.
    func testASessionOfAnUnknownToolCountsAsTold() async {
        let list = CodexSessions(in: self).list()
        var macs = other((0..<(LinkSession.first - 1)).map { ("x\($0)", 5_000 - $0) })
        macs.told = LinkSession.first
        list.setOtherMacs([macs])
        await list.reload()
        XCTAssertTrue(list.hasMore)
    }

    func testThePagesOfThisMacAndOfAnotherOneStayInOrder() async throws {
        let files = CodexSessions(in: self)
        // This Mac: every 1,000 seconds down from 200,000. The other: every 500 down from 150,000, 130 of them.
        for n in 0..<120 { try files.write("own\(n)", at: 200_000 - n * 1_000) }
        let all = (0..<130).map { ("other\($0)", 150_000 - $0 * 500) }
        let list = files.list()
        list.setOtherMacs([other(Array(all.prefix(100)))])
        var asked: [Int] = []
        list.onWanted = { count in
            asked.append(count)
            Task { list.setOtherMacs([self.other(Array(all.prefix(count)))]) }
        }
        await list.reload()
        // Its 50th session is at 151,000, before any of the other Mac.
        XCTAssertEqual(list.sessions.count, 50)
        XCTAssertTrue(list.hasMore)
        await list.loadMore()
        XCTAssertEqual(list.sessions.last?.lastActivity, Date(timeIntervalSince1970: 101_000))
        XCTAssertEqual(asked, [], "enough of them are here")
        await list.loadMore()
        XCTAssertEqual(asked, [])
        XCTAssertEqual(list.sessions.last?.lastActivity, Date(timeIntervalSince1970: 100_500), "the 100th of the other Mac")
        while list.hasMore { await list.loadMore() }
        XCTAssertEqual(asked, [200])
        XCTAssertEqual(list.sessions.count, 250)
        XCTAssertEqual(list.sessions.map(\.lastActivity), list.sessions.map(\.lastActivity).sorted(by: >))
    }

    func testAMacThatDoesNotAnswerHoldsNothingUp() async throws {
        let files = CodexSessions(in: self)
        try files.write("old", at: 1)
        let list = files.list(patience: .milliseconds(100))
        let hundred = (0..<100).map { ("x\($0)", 1_000 + $0) }
        for isOnline in [true, false] {
            list.setOtherMacs([other(hundred, isOnline: isOnline)])
            await list.reload()
            while list.hasMore { await list.loadMore() }
            XCTAssertEqual(list.sessions.last?.sessionID, "old")
        }
    }

    func testTheOthersGetTheNewest() async throws {
        let files = CodexSessions(in: self)
        for n in 0..<5 { try files.write("s\(n)", at: n + 1) }
        let newest = await files.list().newest(2)
        XCTAssertEqual(newest.map(\.sessionID), ["s4", "s3"])
        XCTAssertEqual(newest.map(LinkSession.init).first?.title, "Title s4")
    }
}
