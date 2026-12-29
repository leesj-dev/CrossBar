import CrossBarLinkLines
import CrossBarUsage
import XCTest
@testable import CrossBarLink

/// The examples of the contract, field by field.
final class LinkMessagesTests: XCTestCase {
    private let work = AccountKey(rawValue: "claude:0123456789abcdef")
    private let personal = AccountKey(rawValue: "claude:fedcba9876543210")
    private let id = "4a1d1f0e-7f8b-4b53-9a43-1c9a4c0e2b01"

    private func assertWritten(_ message: LinkMessage, _ expected: String, line: UInt = #line) throws {
        let written = try message.line()
        XCTAssertEqual(written.last, 0x0A, line: line)
        XCTAssertEqual(written.filter { $0 == 0x0A }.count, 1, line: line)
        let wanted = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(expected.utf8)) as? NSDictionary, line: line)
        XCTAssertEqual(object(written) as NSDictionary, wanted, line: line)
    }

    func testHello() throws {
        let mac = try XCTUnwrap(UUID(uuidString: "5F0C0B52-3C1E-4A0E-9D57-0D5C1C1F2A10"))
        try assertWritten(
            .hello(LinkHello(appVersion: "0.2.3", macID: mac, macName: "Test Mac", phone: true)),
            #"{"type":"hello","protocol":1,"app_version":"0.2.3","mac":{"id":"5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10","name":"Test Mac"},"phone":true,"macs":false}"#)
    }

    func testLimits() throws {
        var session = LimitResource(kind: "consumption", unit: "percent")
        session.used = 42
        session.limit = 100
        session.remaining = 58
        session.utilization = 0.42
        session.resetsAt = "2026-12-27T07:00:00.000Z"
        session.windowSeconds = 18_000
        var balance = LimitResource(kind: "balance", unit: "usd")
        balance.available = 12.5
        let router = AccountKey(rawValue: "openrouter:local-5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10-7d3c9a10-0000-4000-8000-000000000001")
        try assertWritten(.limits([
            LinkAccount(
                key: work, provider: "claude", providerName: "Claude", name: "Work", plan: "Max", fetchedAt: 1_798_340_400,
                expiresAt: 1_798_341_000, resources: ["session": session], titles: ["session": "Session"]),
            LinkAccount(
                key: personal, provider: "claude", providerName: "Claude", name: "Personal", problem: "Sign in again to read usage."),
            LinkAccount(
                key: router, provider: "openrouter", providerName: "OpenRouter", name: "OpenRouter", fetchedAt: 1_798_340_400,
                expiresAt: 1_798_341_000, resources: ["balance": balance])
        ]), """
        {"type":"limits","accounts":[
          {"key":"claude:0123456789abcdef","provider":"claude","provider_name":"Claude","name":"Work","plan":"Max",
           "fetched_at":1798340400,"expires_at":1798341000,
           "resources":{
             "session":{"kind":"consumption","unit":"percent","used":42,"limit":100,"remaining":58,"utilization":0.42,"resetsAt":"2026-12-27T07:00:00.000Z","windowSeconds":18000}},
           "titles":{"session":"Session"}},
          {"key":"claude:fedcba9876543210","provider":"claude","provider_name":"Claude","name":"Personal","problem":"Sign in again to read usage.","resources":{}},
          {"key":"openrouter:local-5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10-7d3c9a10-0000-4000-8000-000000000001","provider":"openrouter","provider_name":"OpenRouter","name":"OpenRouter",
           "fetched_at":1798340400,"expires_at":1798341000,
           "resources":{"balance":{"kind":"balance","unit":"usd","available":12.5}}}]}
        """)
    }

    func testSeats() throws {
        let codex = AccountKey(rawValue: "codex:00112233445566aa")
        let apps = [
            SeatState(app: .claudeApp, presence: .inUse, current: [work], ready: [work], effect: .restartsApp),
            SeatState(app: .claudeCode, presence: .inUse, current: [work], ready: [work], ended: [personal], effect: .immediate),
            SeatState(app: .codex, presence: .inUse, current: [codex], ready: [codex], effect: .restartsApp,
                      problem: "The last account change didn't finish."),
            SeatState(app: .antigravity, presence: .notInstalled, effect: .immediate)
        ]
        let list = """
        "apps":[
          {"app":"claudeApp","presence":"inUse","current":["claude:0123456789abcdef"],"ready":["claude:0123456789abcdef"],"effect":"restartsApp"},
          {"app":"claudeCode","presence":"inUse","current":["claude:0123456789abcdef"],"ready":["claude:0123456789abcdef"],"ended":["claude:fedcba9876543210"],"effect":"immediate"},
          {"app":"codex","presence":"inUse","current":["codex:00112233445566aa"],"ready":["codex:00112233445566aa"],"effect":"restartsApp","problem":"The last account change didn't finish."},
          {"app":"antigravity","presence":"notInstalled","current":[],"ready":[],"effect":"immediate"}]
        """
        try assertWritten(.seats(apps, busy: LinkBusy(app: .codex, account: codex)),
                          #"{"type":"seats","busy":{"app":"codex","account":"codex:00112233445566aa"},\#(list)}"#)
        try assertWritten(.seats(apps, busy: nil), #"{"type":"seats",\#(list)}"#)
    }

    func testTheOthers() throws {
        try assertWritten(
            .costs(["claude": [LinkCost(start: 1_798_339_800, dollars: 0.4125), LinkCost(start: 1_798_340_400, dollars: 1.02)], "codex": []]),
            #"{"type":"costs","costs":{"claude":[[1798339800,0.4125],[1798340400,1.02]],"codex":[]}}"#)
        try assertWritten(.publish(origin: "https://test-mac.example.ts.net:8443"),
                          #"{"type":"publish","origin":"https://test-mac.example.ts.net:8443"}"#)
        try assertWritten(.publish(origin: nil), #"{"type":"publish","origin":null}"#)
        try assertWritten(.pairStart(.phone(canChange: false)), #"{"type":"pair_start","can_change":false}"#)
        try assertWritten(.pairStart(.mac), #"{"type":"pair_start","mac":true}"#)
        try assertWritten(
            .change(id: id, LinkWish(mac: "m", app: .codex, account: work, confirmedSessions: 2)),
            #"{"type":"change","id":"\#(id)","mac":"m","app":"codex","account_id":"claude:0123456789abcdef","confirmed_sessions":2}"#)
        try assertWritten(.pairCancel, #"{"type":"pair_cancel"}"#)
        try assertWritten(.deviceRole(id: "d", canChange: true), #"{"type":"device_role","id":"d","can_change":true}"#)
        try assertWritten(.deviceRemove(id: "d"), #"{"type":"device_remove","id":"d"}"#)
        try assertWritten(.started(id: id), #"{"type":"started","id":"\#(id)"}"#)
        try assertWritten(.result(id: id, .done), #"{"type":"result","id":"\#(id)","status":"done"}"#)
        try assertWritten(.result(id: id, .failed("Codex is running in a terminal. Quit it, then try again.")),
                          #"{"type":"result","id":"\#(id)","status":"failed","message":"Codex is running in a terminal. Quit it, then try again."}"#)
        try assertWritten(
            .result(id: id, .needsConfirmation(
                sessions: 2, title: "Change Claude to Personal?", message: "Claude will quit and reopen. 2 Code sessions in it will stop.",
                confirm: "Quit and Reopen")),
            #"{"type":"result","id":"\#(id)","status":"needs_confirmation","sessions":2,"title":"Change Claude to Personal?","message":"Claude will quit and reopen. 2 Code sessions in it will stop.","confirm":"Quit and Reopen"}"#)
    }

    private func assertRead(_ line: String, _ expected: LinkEvent?, at source: UInt = #line) throws {
        XCTAssertEqual(try LinkEvent.parse(Data(line.utf8)), expected, line: source)
    }

    func testWhatTheServerSays() throws {
        try assertRead(#"{"type":"ready","protocol":1,"version":"0.1.0","port":49210,"history_since":1797033600}"#,
                       .ready(LinkReady(version: "0.1.0", port: 49_210, historySince: 1_797_033_600)))
        try assertRead(#"{"type":"ready","protocol":1,"version":"0.1.0","later":[1]}"#, .ready(LinkReady(version: "0.1.0")))
        try assertRead(
            #"{"type":"devices","devices":[{"id":"0b6f8a3e-5a0e-4a53-8f0b-0f6f2c0f7f11","name":"iPhone","can_change":true,"created_at":1798340000,"last_seen_at":1798340400}]}"#,
            .devices([LinkDevice(id: "0b6f8a3e-5a0e-4a53-8f0b-0f6f2c0f7f11", name: "iPhone", canChange: true,
                                 createdAt: 1_798_340_000, lastSeenAt: 1_798_340_400)]))
        try assertRead(#"{"type":"pairing","code":"7K3M-Q9TD","can_change":false,"expires_at":1798341000}"#,
                       .pairing(.code("7K3M-Q9TD", for: .phone(canChange: false), expiresAt: 1_798_341_000)))
        for (word, end) in [("used", LinkPairing.End.used), ("expired", .expired), ("locked", .locked), ("cancelled", .cancelled)] {
            try assertRead(#"{"type":"pairing","ended":"\#(word)"}"#, .pairing(.ended(end)))
        }
        try assertRead(#"{"type":"request","id":"\#(id)","kind":"refresh","expires_at":1798340430}"#,
                       .request(LinkRequest(id: id, kind: .refresh, expiresAt: 1_798_340_430)))
        try assertRead(
            #"{"type":"request","id":"\#(id)","kind":"change","expires_at":1798340430,"app":"claudeApp","account":"claude:fedcba9876543210","confirmed_sessions":2}"#,
            .request(LinkRequest(id: id, kind: .change(.claudeApp, to: personal, confirmedSessions: 2), expiresAt: 1_798_340_430)))
        try assertRead(
            #"{"type":"request","id":"\#(id)","kind":"change","expires_at":1798340430,"app":"claudeApp","account":"claude:fedcba9876543210"}"#,
            .request(LinkRequest(id: id, kind: .change(.claudeApp, to: personal, confirmedSessions: nil), expiresAt: 1_798_340_430)))
    }

    func testWhatTheServerSaysOfOtherMacs() throws {
        try assertRead(#"{"type":"pairing","code":"7K3M-Q9TD","can_change":false,"mac":true,"expires_at":1798341000}"#,
                       .pairing(.code("7K3M-Q9TD", for: .mac, expiresAt: 1_798_341_000)))
        try assertRead(
            #"{"type":"devices","devices":[{"id":"d","name":"Mac mini","can_change":false,"mac":"m","created_at":1,"last_seen_at":2}]}"#,
            .devices([LinkDevice(id: "d", name: "Mac mini", canChange: false, mac: "m", createdAt: 1, lastSeenAt: 2)]))
        let seat = #"{"app":"codex","presence":"inUse","current":["codex:a"],"ready":["codex:a"],"effect":"restartsApp"}"#
        let codex = AccountKey(rawValue: "codex:a")
        try assertRead(
            """
            {"type":"macs","macs":[{"id":"m","name":"Mac mini","online":false,"last_seen_at":5,"names":{"codex:a":"Team"},
              "busy":{"app":"codex","account":"codex:a"},"apps":[\(seat),{"app":"later","presence":"inUse"}]}],
             "changes":[{"id":"c","mac":"m","app":"codex","account_id":"codex:a","state":"needs_confirmation","sessions":2,"title":"T","message":"M","confirm":"C"}]}
            """,
            .macs(LinkMacs(
                macs: [LinkMac(
                    id: "m", name: "Mac mini", isOnline: false, lastSeenAt: 5,
                    apps: [SeatState(app: .codex, presence: .inUse, current: [codex], ready: [codex], effect: .restartsApp)],
                    busy: LinkBusy(app: .codex, account: codex), names: [codex: "Team"])],
                changes: [LinkChange(id: "c", state: .needsConfirmation, message: "M", sessions: 2, title: "T", confirm: "C")])))
    }

    func testSessions() throws {
        let one = LinkSession(tool: "codex", id: "a", title: "Title", folder: "/work", lastActivity: 1_798_340_400, isRunning: true)
        let two = LinkSession(tool: "grok", id: "b", title: String(repeating: "x", count: 300), folder: nil, lastActivity: 1, isRunning: false)
        XCTAssertEqual(two.title.count, 200)
        // The same on every Mac and in every version, or everything would be sent again.
        XCTAssertEqual([one.day, two.day], [44, 229])
        try assertWritten(
            .sessions(LinkSessions(days: [one.day: [one]], allDays: [one.day])),
            #"{"type":"sessions","days":[[44,[["codex","a","Title","/work",1798340400,true]]]],"all_days":[44]}"#)
        var remote = one
        remote.host = "macmini"
        let json = #"["codex","a","Title","/work",1798340400,true,"macmini"]"#
        XCTAssertEqual(try JSONDecoder().decode(LinkSession.self, from: Data(json.utf8)), remote)
        XCTAssertEqual(try JSONDecoder().decode(LinkSession.self, from: JSONEncoder().encode(remote)), remote)
        let later = #"["codex","a","Title","/work",1798340400,true,7]"#
        XCTAssertEqual(try JSONDecoder().decode(LinkSession.self, from: Data(later.utf8)), one, "from a later version")
        try assertWritten(.sessionsWanted(200), #"{"type":"sessions_wanted","count":200}"#)
        let news = #"{"type":"sessions","revision":"s.1","is_all":true,"is_last":true,"days":[{"mac":"m","day":44,"parts":[["codex","a","Title","/work",1798340400,true],["codex","b","No folder",null,1,false],["broken"]]}]}"#
        guard case .sessions(let told) = try LinkEvent.parse(Data(news.utf8)) else { return XCTFail("not sessions") }
        XCTAssertEqual(told.days.first?.parts.map(\.title), ["Title", "No folder"])
        XCTAssertEqual(told.days.first?.parts.first, one)
        XCTAssertEqual(try LinkEvent.parse(Data(#"{"type":"sessions_wanted","count":200}"#.utf8)), .sessionsWanted(200))
    }

    func testUnknownTypesAreIgnoredAndBrokenLinesAreErrors() throws {
        try assertRead(#"{"type":"weather","sun":true}"#, nil)
        try assertRead(#"{"type":"request","id":"x","kind":"dance","expires_at":1}"#, nil)
        for line in ["", "{", "[]", #"{"type":"ready","protocol":2,"version":"9"}"#, #"{"type":"pairing"}"#, #"{"no":"type"}"#] {
            XCTAssertThrowsError(try LinkEvent.parse(Data(line.utf8)), line)
        }
    }

    // MARK: Writing and reading back

    func testEveryMessageSurvivesWritingAndReadingBack() throws {
        let mac = try XCTUnwrap(UUID(uuidString: "5F0C0B52-3C1E-4A0E-9D57-0D5C1C1F2A10"))
        var resource = LimitResource(kind: "consumption", unit: "percent")
        resource.used = 42
        resource.windowSeconds = 18_000
        resource.expiresAt = ["2026-12-30T00:00:00.000Z"]
        var usage = UsagePart(start: 1_798_383_600, harness: .codex, model: "m", session: "codex:a")
        usage.amount.requests = 1
        usage.amount.tokens.input = 7
        let wish = LinkWish(mac: "m", app: .codex, account: work, confirmedSessions: 2)
        let messages: [LinkMessage] = [
            .hello(LinkHello(appVersion: "1", macID: mac, macName: "Test Mac", phone: true)),
            .hello(LinkHello(appVersion: "1", macID: mac, macName: "Test Mac", phone: false, macs: true, namedAt: 5, forwards: true)),
            .limits([LinkAccount(
                key: work, provider: "claude", providerName: "Claude", name: "Work", plan: "Max", problem: "p",
                fetchedAt: 1, expiresAt: 2, resources: ["session": resource])]),
            .seats([SeatState(app: .codex, presence: .inUse, current: [work], ready: [work], effect: .restartsApp, problem: "p")],
                   busy: LinkBusy(app: .codex, account: work)),
            .seats([], busy: nil),
            .costs(["claude": [LinkCost(start: 1, dollars: 0.5)], "codex": []]),
            .usage(LinkUsage(days: [20_814: [usage]], allDays: [20_813, 20_814])),
            .publish(origin: "https://a.example.ts.net:8443"), .publish(origin: nil),
            .pairStart(.phone(canChange: true)), .pairStart(.phone(canChange: false)), .pairStart(.mac), .pairCancel,
            .deviceRole(id: "d", canChange: true), .deviceRemove(id: "d"), .started(id: id),
            .result(id: id, .done), .result(id: id, .failed("f")),
            .result(id: id, .needsConfirmation(sessions: 2, title: "T", message: "M", confirm: "C")),
            .change(id: id, wish), .change(id: id, LinkWish(mac: "m", app: .claudeApp, account: work)),
            .rename(mac: "m", "Desk", namedAt: 3), .rename(mac: "m", "Desk", namedAt: nil),
            .moveHub(to: "m"), .followed
        ]
        for message in messages {
            XCTAssertEqual(try LinkMessage.parse(message.line()), message)
        }
    }

    func testEveryEventSurvivesWritingAndReadingBack() throws {
        let change = LinkRequest.Kind.change(.claudeApp, to: personal, confirmedSessions: 2)
        let codex = AccountKey(rawValue: "codex:a")
        let events: [LinkEvent] = [
            .ready(LinkReady(version: "1", port: 2, historySince: 3)), .ready(LinkReady(version: "1")),
            .devices([LinkDevice(id: "d", name: "n", canChange: true, mac: "m", createdAt: 1, lastSeenAt: 2)]), .devices([]),
            .pairing(.code("7K3M-Q9TD", for: .phone(canChange: true), expiresAt: 1)),
            .pairing(.code("7K3M-Q9TD", for: .phone(canChange: false), expiresAt: 1)),
            .pairing(.code("7K3M-Q9TD", for: .mac, expiresAt: 1)),
            .pairing(.ended(.used)), .pairing(.ended(.expired)), .pairing(.ended(.locked)), .pairing(.ended(.cancelled)),
            .request(LinkRequest(id: id, kind: .refresh, expiresAt: 1)),
            .request(LinkRequest(id: id, kind: change, expiresAt: 1)),
            .request(LinkRequest(id: id, kind: .change(.codex, to: codex, confirmedSessions: nil), expiresAt: 1)),
            .macs(LinkMacs(
                macs: [LinkMac(
                    id: "m", name: "Mac mini", isOnline: false, lastSeenAt: 5,
                    apps: [SeatState(app: .codex, presence: .inUse, current: [codex], ready: [codex], effect: .restartsApp)],
                    busy: LinkBusy(app: .codex, account: codex), names: [codex: "Team"])],
                changes: [LinkChange(id: "c", state: .needsConfirmation, message: "M", sessions: 2, title: "T", confirm: "C")],
                move: LinkHubMove(id: "h", to: "m", problem: "p"))),
            .usage(LinkUsageNews(
                revision: "s.1", isAll: true, isLast: false, days: [LinkUsageNews.Day(mac: "m", day: 1, parts: [])])),
            .renamed(LinkOwnName(name: "Desk", namedAt: 4)),
            .moved(MainMac(origin: "https://a.example.ts.net", id: "m", name: "Mac mini", token: "t"))
        ]
        let encoder = JSONEncoder()
        for event in events {
            XCTAssertEqual(try LinkEvent.parse(encoder.encode(event)), event)
        }
    }
}
