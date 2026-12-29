import CrossBarUsage
import XCTest
@testable import CrossBarLink

/// The main Mac of a test. It answers what the test wants, and news only when there are any.
private final class FakeMain: MacTransport {
    struct Asked: Sendable {
        let line: String
        let token: String?
        let body: [String: any Sendable]
    }

    struct State: Sendable {
        var asked: [Asked] = []
        var news: [String] = []
        var refusal: (status: Int, code: String)?
        var isReachable = true
        var beforeApproval: (@MainActor @Sendable () -> Void)?
        /// How the paths other than news are answered.
        var answers: [String: (Int, String)] = [:]
    }

    let state = Box(State())

    var asked: [Asked] { state.value.asked }
    func count(_ line: String) -> Int { asked.count { $0.line.hasPrefix(line) } }
    func last(_ line: String) -> [String: Any]? { asked.last { $0.line.hasPrefix(line) }?.body }

    func tell(
        _ version: String, wantsState: Bool = false, macs: String = "", changes: String = "", requests: String = "", usage: String = "",
        more: String = ""
    ) {
        state.change {
            $0.news.append(
                #"{"version":"\#(version)","wants_state":\#(wantsState),"macs":[\#(macs)],"changes":[\#(changes)],"requests":[\#(requests)],"usage":"\#(usage)"\#(more)}"#)
        }
    }

    func send(_ request: URLRequest) async throws -> (status: Int, body: Data) {
        let url = request.url!
        let path = url.path().replacingOccurrences(of: "/api/v1/mac", with: "")
        let line = "\(request.httpMethod!) \(path)" + (url.query().map { "?\($0)" } ?? "")
        let body = (request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: any Sendable]) ?? [:]
        let asked = Asked(line: line, token: request.value(forHTTPHeaderField: "Authorization"), body: body)
        state.change { $0.asked.append(asked) }
        let now = state.value
        guard now.isReachable else { throw URLError(.cannotConnectToHost) }
        if let refusal = now.refusal { return (refusal.status, Data(#"{"code":"\#(refusal.code)","error":"Because."}"#.utf8)) }
        guard path == "/updates" else {
            if path.hasPrefix("/requests/") { await now.beforeApproval?() }
            let answer = now.answers[path] ?? (200, "{}")
            return (answer.0, Data(answer.1.utf8))
        }
        for _ in 0..<10 {
            if state.value.refusal != nil || !state.value.isReachable { throw URLError(.networkConnectionLost) }
            if let next = state.value.news.first {
                state.change { $0.news.removeFirst() }
                return (200, Data(next.utf8))
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        return (204, Data())
    }
}

@MainActor
final class MainMacLinkTests: XCTestCase {
    private let origin = "https://mini.example.ts.net:8443"
    private let id = "4a1d1f0e-7f8b-4b53-9a43-1c9a4c0e2b01"
    private let account = AccountKey(rawValue: "codex:b")
    private var main = FakeMain()

    private func make(look: Duration = .milliseconds(20)) -> MainMacLink {
        main = FakeMain()
        var timing = MainMacLink.Timing()
        timing.retries = [.milliseconds(5)]
        timing.look = look
        let link = MainMacLink(
            main: MainMac(origin: origin, id: "m", name: "Mac mini", token: "secret"), macName: "MacBook", transport: main, timing: timing)
        addTeardownBlock { @MainActor in link.stop() }
        return link
    }

    // MARK: Connecting

    func testOnlyALinkFromCrossBarIsRead() {
        XCTAssertEqual(MainMacInvitation(" https://Mini.example.ts.net:8443/#7K3M-Q9TD\n"), MainMacInvitation(origin: origin, code: "7K3M-Q9TD"))
        XCTAssertEqual(MainMacInvitation("https://mini.example.ts.net#A")?.origin, "https://mini.example.ts.net")
        for text in [
            "", "7K3M-Q9TD", "http://mini.example.ts.net:8443/#7K3M", "https://mini.example.ts.net:8443/", "https://a@mini.example.ts.net/#A",
            "https://mini.example.ts.net/page#A", "https://mini.example.ts.net/?a=b#A", "https:///#A", "file:///x#A",
            "https://mini.example.ts.net/#\(String(repeating: "A", count: 21))"
        ] {
            XCTAssertNil(MainMacInvitation(text), text)
        }
    }

    func testPairing() async throws {
        let mac = UUID(), invitation = MainMacInvitation(origin: origin, code: "7K3M-Q9TD")
        main.state.change { $0.answers["/pair"] = (200, #"{"token":"t","mac":{"id":"m","name":"Mac mini"}}"#) }
        let paired = try await MainMacLink.connect(invitation, macID: mac, macName: "MacBook", transport: main)
        XCTAssertEqual(paired, MainMac(origin: origin, id: "m", name: "Mac mini", token: "t"))
        XCTAssertEqual(main.last("POST /pair") as NSDictionary?, [
            "protocol": 1, "code": "7K3M-Q9TD", "mac": ["id": mac.uuidString.lowercased(), "name": "MacBook"]
        ])
        func failure() async -> String? {
            do { _ = try await MainMacLink.connect(invitation, macID: mac, macName: "MacBook", transport: main) } catch { return error.localizedDescription }
            return nil
        }
        main.state.change { $0.refusal = (403, "wrong_code") }
        let refused = await failure()
        XCTAssertEqual(refused, "Because.")
        main.state.change { $0.isReachable = false }
        let lost = await failure()
        XCTAssertEqual(lost?.hasPrefix("Can't reach that Mac."), true)
        main.state.change { ($0.isReachable, $0.refusal, $0.answers) = (true, nil, ["/pair": (200, "<html>")]) }
        let strange = await failure()
        XCTAssertEqual(strange?.hasPrefix("CrossBar can't read"), true)
    }

    func testMacBodiesWithAnEarlierHub() async throws {
        let link = make()
        main.state.change {
            $0.answers["/pair"] = (200, #"{"token":"secret","mac":{"id":"m","name":"Mini"}}"#)
            $0.answers["/invite"] = (200, #"{"code":"ABCD","expires_at":123}"#)
        }
        let paired = try await MainMacLink.connect(.init(origin: origin, code: "ABCD"), macID: XCTUnwrap(UUID(uuidString: id)),
                                                   macName: "Book", namedAt: 7, transport: main)
        XCTAssertEqual(paired, MainMac(origin: origin, id: "m", name: "Mini", token: "secret"))
        let invitation = try await link.invite()
        XCTAssertEqual(invitation.link, "\(origin)/#ABCD")
        XCTAssertEqual(invitation.expiresAt, 123)
        try await link.rename(mac: "b", "Book")
        try await link.moveHub(to: "b")
        try await link.handOver(origin: origin, token: "t")
        await link.giveUp("Expired.")
        for (line, body) in [
            ("POST /pair", #"{"protocol":1,"code":"ABCD","mac":{"id":"4a1d1f0e-7f8b-4b53-9a43-1c9a4c0e2b01","name":"Book"},"named_at":7}"#),
            ("POST /invite", "{}"), ("PUT /name", #"{"mac":"b","name":"Book"}"#), ("PUT /hub", #"{"mac":"b"}"#),
            ("POST /hub/hand-over", #"{"origin":"https://mini.example.ts.net:8443","token":"t"}"#),
            ("POST /hub/give-up", #"{"message":"Expired."}"#)
        ] {
            XCTAssertEqual(main.last(line) as NSDictionary?, try JSONSerialization.jsonObject(with: Data(body.utf8)) as? NSDictionary, line)
        }
    }

    // MARK: Telling

    func testItTellsEverythingWhenAskedAndThenOnlyWhatChanged() async throws {
        let link = make()
        link.onWantsState = { [account] in
            link.send(.limits([LinkAccount(key: account, provider: "codex", providerName: "ChatGPT", name: "Team")]))
            link.send(.seats([], busy: nil))
            link.send(.costs(["codex": [LinkCost(start: 600, dollars: 1)]]))
        }
        main.tell("v1", wantsState: true)
        link.start()
        try await waitUntil { self.main.count("PUT /state") == 1 }
        let all = try XCTUnwrap(main.last("PUT /state"))
        XCTAssertEqual(Set(all.keys), ["protocol", "now", "name", "named_at", "can_move", "is_all", "accounts", "seats", "costs"])
        XCTAssertEqual(all["is_all"] as? Bool, true)
        XCTAssertEqual(all["name"] as? String, "MacBook")
        try await waitUntil { link.status == .connected && self.main.count("GET /updates?after=v1") > 0 }
        XCTAssertTrue(main.asked.allSatisfy { $0.token == "Bearer secret" })

        link.send(.seats([], busy: LinkBusy(app: .codex, account: account)))
        try await waitUntil { self.main.count("PUT /state") == 2 }
        XCTAssertEqual(Set(try XCTUnwrap(main.last("PUT /state")).keys), ["protocol", "now", "name", "named_at", "can_move", "is_all", "seats"])
        XCTAssertEqual(main.last("PUT /state")?["is_all"] as? Bool, false)
    }

    func testWhatCouldNotBeSentIsSentLaterAndOnlyTheNewest() async throws {
        let link = make()
        main.state.change { $0.isReachable = false }
        link.start()
        link.send(.costs(["codex": []]))
        link.send(.limits([]))
        try await waitUntil { link.status == .unreachable && self.main.count("PUT /state") > 1 }
        link.send(.costs(["claude": []]))
        main.state.change { ($0.isReachable, $0.asked) = (true, []) }
        try await waitUntil { link.status == .connected && self.main.count("PUT /state") > 0 }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(main.count("PUT /state"), 1)
        XCTAssertEqual((main.last("PUT /state")?["costs"] as? [String: Any]).map { Array($0.keys) }, ["claude"])
        XCTAssertNotNil(main.last("PUT /state")?["accounts"])
    }

    private func used(_ tokens: Int) -> [UsagePart] {
        var part = UsagePart(start: 1_798_383_600, harness: .codex, model: "m", session: "codex:a")
        part.amount.tokens.input = tokens
        return [part]
    }

    func testTimedOutPiecesAreSentAgain() async throws {
        let link = make()
        main.tell("v1", more: #","sessions":"""#)
        main.state.change {
            $0.answers["/usage"] = (408, "{}")
            $0.answers["/sessions"] = (408, "{}")
        }
        link.start()
        link.send(.usage(LinkUsage(days: [1: used(5)], allDays: [1])))
        try await waitUntil { self.main.count("PUT /usage") >= 2 }
        main.state.change { $0.answers["/usage"] = nil }
        link.send(.sessions(LinkSessions(days: [:], allDays: [])))
        try await waitUntil { self.main.count("PUT /sessions") >= 2 }
        XCTAssertEqual(main.last("PUT /usage")?["all_days"] as? [Int], [1])
        XCTAssertEqual(main.last("PUT /sessions")?["all_days"] as? [Int], [])
        XCTAssertEqual(link.status, .connected)
    }

    func testUsageThatNeverArrivesDoesNotKeepSessionsBack() async throws {
        let link = make()
        main.tell("v1", more: #","sessions":"""#)
        main.state.change { $0.answers["/usage"] = (408, "{}") }
        link.start()
        link.send(.usage(LinkUsage(days: [1: used(5)], allDays: [1])))
        link.send(.sessions(LinkSessions(days: [:], allDays: [])))
        try await waitUntil { self.main.count("PUT /sessions") == 1 && self.main.count("PUT /usage") > 2 }
    }

    func testAReportRefusedAsAnotherVersionIsSaidUntilOneIsTaken() async throws {
        let link = make()
        main.state.change { $0.answers["/state"] = (409, #"{"code":"other_version","error":"No."}"#) }
        link.start()
        link.send(.sessionsWanted(100))
        try await waitUntil { link.status == .otherVersion }
        main.tell("v1")
        try await waitUntil { self.main.count("GET /updates?after=v1") > 1 }
        XCTAssertEqual(link.status, .otherVersion)
        main.state.change { $0.answers["/state"] = nil }
        try await waitUntil { link.status == .connected }
    }

    func testAChangeAskedForAfterRemovalIsRefusedAtOnce() async throws {
        let link = make()
        link.start()
        main.state.change { $0.refusal = (401, "not_paired") }
        try await waitUntil { link.status == .removed }
        link.send(.change(id: "a", LinkWish(mac: "m", app: .codex, account: account)))
        try await waitUntil { link.macs.changes.first?.state == .failed }
        XCTAssertEqual(link.macs.changes.first?.message, "Because.")
    }

    func testUsageGoesInPiecesAndIsSentAgainUntilItArrived() async throws {
        let link = make()
        main.state.change { $0.isReachable = false }
        link.start()
        let all = LinkUsage(days: [1: Array(repeating: used(1)[0], count: 3_000), 2: Array(repeating: used(1)[0], count: 3_000)], allDays: [1, 2])
        link.send(.usage(all))
        try await waitUntil { self.main.count("PUT /usage") > 1 }
        link.send(.usage(LinkUsage(days: [1: used(5), 3: used(3)], allDays: [1, 2, 3])))
        main.state.change { ($0.isReachable, $0.asked) = (true, []) }
        try await waitUntil { self.main.count("PUT /usage") > 0 }
        try await Task.sleep(for: .milliseconds(30))
        let sent = main.asked.filter { $0.line == "PUT /usage" }.compactMap { $0.body["days"] as? [[Any]] }
        XCTAssertEqual(sent.map { $0.compactMap { $0.first as? Int } }, [[1, 2, 3]], "only the newest of day 1, so it fits in one")
        XCTAssertEqual((sent.first?.first?.last as? [Any])?.count, 1)
        XCTAssertEqual(main.last("PUT /usage")?["all_days"] as? [Int], [1, 2, 3])
        XCTAssertEqual(all.pieces().map { $0.days.keys.sorted() }, [[1], [2]])
        XCTAssertEqual(LinkUsage(days: [:], allDays: [1]).pieces(), [LinkUsage(days: [:], allDays: [1])], "a day is gone")
    }

    func testSessionsWaitForAMainMacThatKnowsThem() async throws {
        let link = make()
        var wanted = 0
        link.onSessionsWanted = { wanted = $0 }
        let session = LinkSession(tool: "codex", id: "a", title: "Title", folder: nil, lastActivity: 1, isRunning: false)
        link.send(.sessions(LinkSessions(days: [1: [session]], allDays: [1])))
        main.tell("v1")
        link.start()
        try await waitUntil { self.main.count("GET /updates?after=v1") > 1 }
        XCTAssertFalse(main.asked.contains { $0.line.contains("/sessions") }, "an older one would call it another version")
        XCTAssertEqual(link.status, .connected)

        main.state.change {
            $0.answers["/sessions"] = (200, #"{"revision":"s.7","is_all":true,"is_last":true,"days":[{"mac":"b","day":1,"parts":[["codex","x","There",null,1,true]]}]}"#)
        }
        main.tell("v2", more: #","sessions":"s.7","sessions_wanted":200"#)
        try await waitUntil { link.known.sessions.revision == "s.7" && self.main.count("PUT /sessions") == 1 }
        XCTAssertEqual(link.known.sessions.macs["b"]?[1]?.map(\.title), ["There"])
        XCTAssertEqual(main.last("PUT /sessions")?["all_days"] as? [Int], [1])
        XCTAssertEqual(wanted, 200)
        link.send(.sessionsWanted(300))
        try await waitUntil { self.main.last("PUT /state")?["sessions_wanted"] as? Int == 300 }
    }

    func testItAsksForTheUsageOfTheOthersWhenItChanged() async throws {
        let link = make()
        var told = 0
        link.knownDidChange = { told += 1 }
        let part = #"[1798383600,"codex","m","codex:a",1,7,0,0,0,0.5,1,7]"#
        let unknown = #"[1798383600,"newtool","m","newtool:a",1,7,0,0,0,0.5,1,7]"#
        func answer(_ revision: String, isAll: Bool, isLast: Bool, _ days: String) {
            main.state.change {
                $0.answers["/usage"] = (200, #"{"revision":"\#(revision)","is_all":\#(isAll),"is_last":\#(isLast),"days":[\#(days)]}"#)
            }
        }
        answer("s.1", isAll: true, isLast: false, #"{"mac":"b","day":1,"parts":[\#(part),\#(unknown)]}"#)
        main.tell("v1", usage: "s.2")
        link.start()
        try await waitUntil { self.main.count("GET /usage?after=s.1") > 0 }
        XCTAssertEqual(told, 0, "that isn't all yet")
        answer("s.2", isAll: false, isLast: true, #"{"mac":"b","day":2,"parts":[\#(part)]}"#)
        try await waitUntil { told == 1 }
        XCTAssertEqual(link.known.usage.macs["b"]?.mapValues(\.count), [1: 1, 2: 1])
        XCTAssertEqual(link.known.usage.revision, "s.2")

        let asked = main.count("GET /usage")
        main.tell("v2", usage: "s.2")
        try await waitUntil { self.main.count("GET /updates?after=v2") > 0 }
        XCTAssertEqual(main.count("GET /usage"), asked, "nothing is new")
        answer("s.4", isAll: false, isLast: true, #"{"mac":"b","day":1,"parts":[]},{"mac":"b","day":2,"parts":[]}"#)
        main.tell("v3", usage: "s.4")
        try await waitUntil { told == 2 }
        XCTAssertTrue(link.known.usage.macs.isEmpty)
    }

    // MARK: Requests

    func testStoppingBeforeApprovalDiscardsTheRequest() async throws {
        let link = make()
        link.onRequest = { _ in XCTFail("The link stopped before approval") }
        main.state.change { $0.beforeApproval = { [weak link] in link?.stop() } }
        main.tell("v1", requests: #"{"id":"a","kind":"change","app":"codex","account":"codex:b"}"#)
        link.start()
        try await waitUntil { self.main.count("POST /requests/a") == 1 }
        try await Task.sleep(for: .milliseconds(30))
    }

    func testStoppingDiscardsAQueuedChange() async throws {
        let link = make()
        link.send(.change(id: "a", LinkWish(mac: "m", app: .codex, account: account)))
        link.stop()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(main.count("PUT /changes/a"), 0)
    }

    func testBadUsageAllowsSessionsAndWaitsBeforeRetrying() async throws {
        for status in [400, 200] {
            let link = make(look: .seconds(30))
            main.state.change {
                $0.answers["/usage"] = (status, "{}")
                $0.answers["/sessions"] = (200, #"{"revision":"s","is_all":true,"is_last":true,"days":[]}"#)
            }
            main.tell("v1", usage: "u", more: #","sessions":"s""#)
            link.start()
            try await waitUntil { self.main.count("GET /usage") > 1 || link.known.sessions.revision == "s" }
            try await Task.sleep(for: .milliseconds(30))
            XCTAssertEqual(link.known.sessions.revision, "s")
            XCTAssertEqual(main.count("GET /usage"), 1)
            XCTAssertEqual(link.status, .connected)
            main.state.change { $0.answers["/usage"] = (200, #"{"revision":"u","is_all":true,"is_last":true,"days":[]}"#) }
            link.look()
            try await waitUntil { link.known.usage.revision == "u" }
            link.stop()
        }
    }

    func testUnsafeUsageIsDroppedWithoutLosingOtherParts() throws {
        let good = #"[1798383600,"codex","m","codex:a",1,7,1,0,0,0.5,1,8]"#
        let huge = good.replacingOccurrences(of: ",7,", with: ",\(Int.max),")
        let negative = good.replacingOccurrences(of: ",7,", with: ",-1,")
        let late = good.replacingOccurrences(of: "1798383600", with: "\(Int.max)")
        let parts = "[\(good),\(huge),\(negative),\(late)]"
        let news = #"{"revision":"u","is_all":true,"is_last":true,"days":[{"mac":"b","day":1,"parts":\#(parts)}]}"#
        let received = try JSONDecoder().decode(LinkUsageNews.self, from: Data(news.utf8))
        XCTAssertEqual(received.days.first?.parts.map(\.amount.tokens.input), [7])
        let cached = #"{"revision":"u","macs":{"b":{"1":\#(parts)}}}"#
        let saved = try JSONDecoder().decode(OtherMacsDays<UsagePart>.self, from: Data(cached.utf8))
        XCTAssertEqual(saved.macs["b"]?[1]?.map(\.amount.tokens.input), [7])
    }

    func testARequestRunsOnlyAfterItWasApproved() async throws {
        let link = make()
        var requests: [LinkRequest] = []
        link.onRequest = { requests.append($0) }
        let change = #"{"id":"\#(id)","kind":"change","app":"codex","account":"codex:b","confirmed_sessions":2}"#
        let late = #"{"id":"late","kind":"refresh"}"#
        main.state.change { $0.answers["/requests/late"] = (409, #"{"code":"too_late","error":"No."}"#) }
        main.tell("v1", requests: "\(change),\(late),{\"id\":\"x\",\"kind\":\"dance\"}")
        main.tell("v2", requests: change)
        link.start()
        try await waitUntil { requests.count == 1 && self.main.count("POST /requests/late") == 1 }
        try await waitUntil { self.main.count("GET /updates?after=v2") > 0 }
        XCTAssertEqual(requests.map(\.id), [id])
        XCTAssertEqual(requests[0].kind, .change(.codex, to: account, confirmedSessions: 2))
        XCTAssertEqual(main.last("POST /requests/\(id)") as NSDictionary?, ["status": "started"])
        XCTAssertEqual(main.count("POST /requests/x"), 0)

        // The state first, then the result, once and for its own requests only.
        link.send(.seats([], busy: nil))
        link.send(.result(id: id, .failed("No.")))
        link.send(.result(id: "someone", .done))
        try await waitUntil { self.main.last("POST /requests/\(self.id)")?["message"] as? String == "No." }
        let lines = main.asked.map(\.line)
        XCTAssertLessThan(try XCTUnwrap(lines.lastIndex(of: "PUT /state")), try XCTUnwrap(lines.lastIndex(of: "POST /requests/\(id)")))
        XCTAssertEqual(main.count("POST /requests/someone"), 0)
        XCTAssertEqual(link.status, .connected, "a refused request says nothing about the connection")
    }

    func testChangesOfThisMac() async throws {
        let link = make()
        link.start()
        try await waitUntil { link.status == .connected }
        let wish = LinkWish(mac: "m", app: .codex, account: account)
        func state(_ id: String) -> LinkChange.State? { link.macs.changes.first { $0.id == id }?.state }
        main.state.change {
            $0.answers["/changes/a"] = (202, #"{"id":"a","state":"waiting"}"#)
            $0.answers["/changes/b"] = (409, #"{"code":"offline","error":"That Mac isn't connected now."}"#)
        }
        link.send(.change(id: "a", wish))
        link.send(.change(id: "b", wish))
        try await waitUntil { state("b") == .failed }
        XCTAssertEqual(link.macs.changes.first { $0.id == "b" }?.message, "That Mac isn't connected now.")
        XCTAssertEqual(state("a"), .waiting)
        XCTAssertEqual(link.status, .connected)
        main.tell("v1", changes: #"{"id":"a","state":"running"}"#)
        try await waitUntil { state("a") == .running }
        // It was started over and knows nothing of the change.
        main.tell("v2")
        try await waitUntil { state("a") == .unknown }

        main.state.change { $0.isReachable = false }
        link.send(.change(id: "c", wish))
        try await waitUntil { state("c") == .unknown }
    }

    // MARK: States

    func testWhatIsInTheWay() async throws {
        for (status, code, expected) in [
            (403, "macs_off", MainMacLink.Status.off), (404, "unknown_path", .otherVersion), (409, "other_version", .otherVersion),
            (403, "forbidden_host", .unreachable), (502, "", .unreachable), (401, "not_paired", .removed)
        ] {
            let link = make()
            main.state.change { $0.refusal = (status, code) }
            link.start()
            try await waitUntil { link.status == expected }
            main.state.change { ($0.refusal, $0.asked) = (nil, []) }
            if expected == .removed {
                link.send(.limits([]))
                try await Task.sleep(for: .milliseconds(40))
                XCTAssertTrue(main.asked.isEmpty, "it gives up")
            } else {
                try await waitUntil { link.status == .connected }
            }
        }
    }

    func testLookingAgainDoesNotWait() async throws {
        let link = make(look: .seconds(600))
        main.state.change { $0.refusal = (403, "macs_off") }
        link.start()
        try await waitUntil { link.status == .off }
        main.state.change { $0.refusal = nil }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(link.status, .off)
        link.look()
        try await waitUntil { link.status == .connected }
        let before = main.count("GET")
        link.look()
        try await waitUntil { self.main.count("GET") > before }
        XCTAssertEqual(link.status, .connected)
    }

    func testStoppingAsksNothingMoreAndLeavingSaysSo() async throws {
        let link = make()
        link.start()
        try await waitUntil { link.status == .connected }
        await link.leave()
        try await Task.sleep(for: .milliseconds(80))
        // The question that was already on its way can still arrive.
        let after = main.asked.map(\.line).drop { $0 != "DELETE " }
        XCTAssertEqual(after.first, "DELETE ")
        XCTAssertLessThanOrEqual(after.count, 2)
        XCTAssertTrue(after.dropFirst().allSatisfy { $0.hasPrefix("GET /updates") }, "\(after)")
    }

    // MARK: The hub

    func testAMacFollowsTheHubWithTheTokenItHas() async throws {
        let link = make()
        var moved: [MainMac] = []
        link.onMoved = { moved.append($0) }
        for unsafe in ["http://book.example.ts.net", "https://book.example.ts.net:8443"] {
            main.state.change { $0.answers["/state"] = (410, #"{"code":"moved","error":"E","hub":{"id":"b","name":"Book","origin":"\#(unsafe)"}}"#) }
            link.start()
            link.send(.seats([], busy: LinkBusy(app: .codex, account: AccountKey(rawValue: unsafe))))
            if unsafe.hasPrefix("https") { try await waitUntil { !moved.isEmpty } } else {
                try await waitUntil { self.main.count("PUT /state") > 0 }
            }
        }
        XCTAssertEqual(moved, [MainMac(origin: "https://book.example.ts.net:8443", id: "b", name: "Book", token: "secret")])
        XCTAssertEqual(link.status, .moved)
    }

    func testAnEarlierVersionIsTold() async throws {
        let link = make()
        main.tell("v1")
        link.start()
        try await waitUntil { link.status == .connected }
        XCTAssertFalse(link.isCurrent)
        main.state.change { $0.refusal = (404, "unknown_path") }
        do {
            _ = try await link.invite()
            XCTFail("it can't")
        } catch { XCTAssertEqual(error.localizedDescription, "Update CrossBar on Mac mini first.") }
    }
}
