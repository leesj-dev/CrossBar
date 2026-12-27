import CrossBarSeats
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
        /// How the paths other than news are answered.
        var answers: [String: (Int, String)] = [:]
    }

    let state = Box(State())

    var asked: [Asked] { state.value.asked }
    func count(_ line: String) -> Int { asked.count { $0.line.hasPrefix(line) } }
    func last(_ line: String) -> [String: Any]? { asked.last { $0.line.hasPrefix(line) }?.body }

    func tell(_ version: String, wantsState: Bool = false, macs: String = "", changes: String = "", requests: String = "") {
        state.change {
            $0.news.append(
                #"{"version":"\#(version)","wants_state":\#(wantsState),"macs":[\#(macs)],"changes":[\#(changes)],"requests":[\#(requests)]}"#)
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
        XCTAssertEqual(Set(all.keys), ["protocol", "now", "name", "is_all", "accounts", "seats", "costs"])
        XCTAssertEqual(all["is_all"] as? Bool, true)
        XCTAssertEqual(all["name"] as? String, "MacBook")
        try await waitUntil { link.status == .connected && self.main.count("GET /updates?after=v1") > 0 }
        XCTAssertTrue(main.asked.allSatisfy { $0.token == "Bearer secret" })

        link.send(.seats([], busy: LinkBusy(app: .codex, account: account)))
        try await waitUntil { self.main.count("PUT /state") == 2 }
        XCTAssertEqual(Set(try XCTUnwrap(main.last("PUT /state")).keys), ["protocol", "now", "name", "is_all", "seats"])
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

    // MARK: Requests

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
        XCTAssertEqual(main.asked.last?.line, "DELETE ")
        let count = main.asked.count
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(main.asked.count, count)
    }
}
