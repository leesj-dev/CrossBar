import CrossBarLinkLines
import CrossBarMessages
import Foundation
import XCTest
@testable import CrossBarServer

private let mini = TestServer.mac
private let book = "9c2f6f0e-2222-4c55-8a7b-0d5c1c1f2a12"
private let studio = "9c2f6f0e-3333-4c55-8a7b-0d5c1c1f2a13"
private let origin = "https://book.example.ts.net:8443"
private let now = TestServer.now
private let moveWithin = 300
private let forwardFor = 30 * 86_400

private func encoded(_ value: Any) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]), as: UTF8.self)
}

private func object(_ value: Any) -> NSObject { json(encoded(value)) }

private protocol Served: AnyObject {
    var state: ServerState { get }
    var now: Int { get }
    func tell(_ message: String)
    func sent() -> [NSObject]
    func send(_ method: String, _ target: String, _ headers: [(String, String)], _ body: String) -> TestServer.Got
}

extension TestServer: Served {}

/// The server on another Mac, which isn't a hub yet.
private final class Book: Served {
    let state: ServerState
    let now = TestServer.now

    init(database: Database? = nil) throws {
        state = ServerState(
            database: try database ?? .inMemory(), macID: book, name: LinkOwnName(name: "MacBook", namedAt: 0), port: 49300)
        if database != nil { try state.knowMacs() }
        tell(encoded(["type": "publish", "origin": origin]))
    }

    func tell(_ message: String) {
        guard let message = try! LinkMessage.parse(Data(message.utf8)) else { return }
        state.receive(message, now: now)
    }

    func sent() -> [NSObject] {
        defer { state.events = [] }
        return state.events.map { json($0) }
    }

    func send(_ method: String, _ target: String, _ headers: [(String, String)], _ body: String) -> TestServer.Got {
        .init(reply: state.respond(RequestHead(method: method, target: target, headers: Headers(headers)), body: Data(body.utf8), now: now))
    }
}

@discardableResult
private func send(_ server: any Served, _ token: String, _ method: String, _ path: String, _ body: Any? = nil) -> TestServer.Got {
    let headers = [("host", server.state.published ?? ""), ("authorization", "Bearer \(token)")]
    return server.send(method, "/api/v1/mac\(path)", headers, body.map(encoded) ?? "")
}

/// Connects a Mac to the server and returns its token.
private func connect(_ server: any Served, _ id: String, _ name: String) -> String {
    _ = server.sent()
    server.tell(#"{"type":"pair_start","mac":true}"#)
    let code = server.sent()[0]["code"].text
    let body = encoded(["protocol": 1, "code": code, "mac": ["id": id, "name": name]] as [String: Any])
    return server.send("POST", "/api/v1/mac/pair", [("host", server.state.published ?? "")], body).body["token"].text
}

@discardableResult
private func report(
    _ server: TestServer, _ token: String, _ name: String, _ namedAt: Int, _ canMove: Bool
) -> TestServer.Got {
    let body: [String: Any] = [
        "protocol": 1, "now": server.now, "name": name, "named_at": namedAt, "can_move": canMove, "is_all": true
    ]
    return send(server, token, "PUT", "/state", body)
}

@discardableResult
private func updates(_ server: any Served, _ id: String, _ token: String) -> TestServer.Got {
    server.state.isWaiting(mac: id, now: server.now)
    return send(server, token, "GET", "/updates")
}

private func store(_ server: any Served, _ account: String, _ mac: String, _ at: String, _ used: Double) throws {
    try server.state.database.store(account: account, resource: "weekly", mac: mac, sample(at, used), onConflict: .keep)
}

private func count(_ server: any Served, _ table: String) throws -> Int {
    try server.state.database.connection.first("SELECT count(*) FROM \(table)") { try $0.int(0) } ?? -1
}

/// Copies everything as the app does, and says in how many parts.
@discardableResult
private func copyAll(_ from: TestServer, _ token: String, _ to: any Served, _ since: String) -> Int {
    var after = ""
    var parts = 0
    while parts < 100 {
        let got = send(from, token, "GET", "/hub/archive?after=\(after)\(since)")
        XCTAssertEqual(got.status, 200)
        _ = to.sent()
        XCTAssertNoThrow(try to.state.takePage(got.reply.body, firstFrom: after.isEmpty ? mini : nil))
        parts += 1
        guard let next = got.body["next"] as? String else { break }
        after = next
    }
    return parts
}

private func takeOver(_ to: any Served) -> String {
    _ = to.sent()
    do { return try to.state.beginTakingOver(id: mini, name: "Mac mini", now: now) }
    catch { XCTFail("\(error)"); return "" }
}

/// A hub with two Macs, of which one is off.
private func hub() throws -> (TestServer, String, String) {
    let server = try TestServer()
    let studioToken = connect(server, studio, "Studio")
    XCTAssertEqual(report(server, studioToken, "Studio", 0, true).status, 200)
    let usage: [String: Any] = ["days": [[20000, [["s"]]] as [Any]], "all_days": [20000]]
    XCTAssertEqual(send(server, studioToken, "PUT", "/usage", usage).status, 200)
    let bookToken = connect(server, book, "MacBook")
    XCTAssertEqual(report(server, bookToken, "MacBook", 0, true).status, 200)
    XCTAssertEqual(updates(server, book, bookToken).status, 200)
    return (server, bookToken, studioToken)
}

final class HubTests: XCTestCase {
    func testTheHubMovesWithItsHistoryAndItsMacs() throws {
        let (server, bookToken, studioToken) = try hub()
        let own = try count(server, "sample")
        try server.state.database.connection.transaction {
            for day in 0..<9000 {
                var one = sample("2026-01-01T00:00Z", 1)
                one.fetchedAt += day * 60
                try server.state.database.store(
                    account: day % 2 == 0 ? "claude:a" : "claude:b", resource: "weekly", mac: studio, one, onConflict: .keep)
            }
        }
        let next = try Book()
        try store(next, "claude:a", book, "2026-12-01T00:00Z", 7)

        XCTAssertEqual(send(server, bookToken, "PUT", "/hub", ["mac": book]).status, 200)
        let news = updates(server, book, bookToken).body
        XCTAssertEqual(news["take_over"], object(true))
        XCTAssertEqual(news["move"]["to"].text, book)
        XCTAssertEqual(updates(server, studio, studioToken).body["take_over"], object(false))

        let token = takeOver(next)
        XCTAssertEqual(copyAll(server, bookToken, next, ""), 4)
        XCTAssertEqual(try count(next, "sample"), own + 9000 + 1)
        // Something new comes in before the end.
        try store(server, "claude:c", mini, "2026-12-27T00:00Z", 5)
        let offer = ["origin": origin, "token": token]
        for _ in 0..<2 {
            XCTAssertEqual(send(server, bookToken, "POST", "/hub/hand-over", offer).status, 200)
        }
        let told = server.sent().filter { $0["type"].text == "moved" }
        XCTAssertEqual(told, [object(["type": "moved", "id": book, "name": "MacBook", "origin": origin, "token": token])])
        copyAll(server, bookToken, next, "&since=\(now)")
        XCTAssertEqual(try count(next, "sample"), own + 9000 + 2, "nothing is lost")
        XCTAssertTrue(try next.state.database.news(.usage, for: book, after: "").isLast)
        XCTAssertEqual(try count(next, "usage"), 1)

        // The Mac that was off learns the way and connects with the token it has.
        let elsewhere = updates(server, studio, studioToken)
        XCTAssertEqual(elsewhere.refusal, "410 moved")
        XCTAssertEqual(elsewhere.body["hub"], object(["id": book, "name": "MacBook", "origin": origin]))
        for (id, token) in [(studio, studioToken), (mini, token)] {
            XCTAssertEqual(try next.state.database.device(tokenHash: Secret.hash(token))?.came, false)
            XCTAssertEqual(updates(next, id, token).status, 200)
            XCTAssertEqual(try next.state.database.device(tokenHash: Secret.hash(token))?.came, true)
        }
        XCTAssertEqual(send(server, studioToken, "DELETE", "").status, 200)
        XCTAssertEqual(updates(server, studio, studioToken).refusal, "401 not_paired")
    }

    func testLastCopyRemovesOnlyMacsThatNeverConnectedHere() throws {
        for connected in [false, true] {
            let (server, bookToken, studioToken) = try hub()
            let next = try Book()
            server.tell(encoded(["type": "move_hub", "mac": book]))
            let token = takeOver(next)
            copyAll(server, bookToken, next, "")
            if connected { XCTAssertEqual(updates(next, studio, studioToken).status, 200) }
            XCTAssertEqual(send(server, studioToken, "DELETE", "").status, 200)
            send(server, bookToken, "POST", "/hub/hand-over", ["origin": origin, "token": token])
            copyAll(server, bookToken, next, "&since=\(now)")
            XCTAssertEqual(next.state.others[studio] != nil, connected)
            XCTAssertEqual(updates(next, studio, studioToken).status, connected ? 200 : 401)
            XCTAssertEqual(updates(next, mini, token).status, 200)
        }
    }

    func testLastCopyReplacesOnlyTokensThatWereNeverUsedHere() throws {
        for connected in [false, true] {
            let (server, bookToken, studioToken) = try hub()
            let next = try Book()
            server.tell(encoded(["type": "move_hub", "mac": book]))
            let token = takeOver(next)
            copyAll(server, bookToken, next, "")
            if connected { XCTAssertEqual(updates(next, studio, studioToken).status, 200) }
            let replacement = connect(server, studio, "Office")
            XCTAssertEqual(send(server, bookToken, "POST", "/hub/hand-over", ["origin": origin, "token": token]).status, 200)
            copyAll(server, bookToken, next, "&since=\(now)")
            XCTAssertEqual(updates(next, studio, studioToken).status, connected ? 200 : 401)
            XCTAssertEqual(updates(next, studio, replacement).status, connected ? 401 : 200)
        }
    }

    func testLastCopyDoesNotBringBackAMacThatLeftHere() throws {
        let (server, bookToken, studioToken) = try hub()
        let next = try Book()
        server.tell(encoded(["type": "move_hub", "mac": book]))
        let token = takeOver(next)
        copyAll(server, bookToken, next, "")
        send(server, bookToken, "POST", "/hub/hand-over", ["origin": origin, "token": token])
        XCTAssertEqual(updates(next, studio, studioToken).status, 200)
        XCTAssertEqual(send(next, studioToken, "DELETE", "").status, 200)
        copyAll(server, bookToken, next, "&since=\(now)")
        XCTAssertNil(next.state.others[studio])
        XCTAssertEqual(updates(next, studio, studioToken).status, 401)
    }

    func testLastCopyKeepsAMacThatPairedHere() throws {
        for isListed in [false, true] {
            let (server, bookToken, studioToken) = try hub()
            let next = try Book()
            server.tell(encoded(["type": "move_hub", "mac": book]))
            let token = takeOver(next)
            copyAll(server, bookToken, next, "")
            if !isListed { XCTAssertEqual(send(server, studioToken, "DELETE", "").status, 200) }
            let paired = connect(next, studio, "Studio")
            send(server, bookToken, "POST", "/hub/hand-over", ["origin": origin, "token": token])
            copyAll(server, bookToken, next, "&since=\(now)")
            XCTAssertEqual(updates(next, studio, paired).status, 200)
        }
    }

    func testAPageThatArrivesTwiceRemovesNobody() throws {
        let (server, bookToken, studioToken) = try hub()
        let next = try Book()
        server.tell(encoded(["type": "move_hub", "mac": book]))
        let token = takeOver(next)
        let empty = try HubArchive(phone: false).reply().body
        copyAll(server, bookToken, next, "")
        send(server, bookToken, "POST", "/hub/hand-over", ["origin": origin, "token": token])
        copyAll(server, bookToken, next, "&since=\(now)")
        XCTAssertEqual(updates(next, studio, studioToken).status, 200)
        XCTAssertEqual(updates(next, mini, token).status, 200)
        try next.state.takePage(empty, firstFrom: mini)
        try next.state.takePage(empty, firstFrom: mini)
        XCTAssertEqual(updates(next, studio, studioToken).status, 200)
        XCTAssertEqual(updates(next, mini, token).status, 200)
    }

    func testLastCopyKeepsTheDaysReportedHere() throws {
        let (server, bookToken, studioToken) = try hub()
        let next = try Book()
        server.tell(encoded(["type": "move_hub", "mac": book]))
        let token = takeOver(next)
        try server.state.database.write(.sessions, mac: studio, day: 1, parts: "[1]")
        copyAll(server, bookToken, next, "")
        send(server, bookToken, "POST", "/hub/hand-over", ["origin": origin, "token": token])
        let body: [String: Any] = ["protocol": 1, "now": now, "name": "Studio", "is_all": true]
        XCTAssertEqual(send(next, studioToken, "PUT", "/state", body).status, 200)
        try next.state.database.write(.usage, mac: studio, day: 20000, parts: "[2]")
        try next.state.database.write(.sessions, mac: studio, day: 1, parts: "[]")
        copyAll(server, bookToken, next, "&since=\(now)")
        XCTAssertEqual(try next.state.database.copiedDays(.usage, after: 0).days.map(\.parts), ["[2]"])
        XCTAssertTrue(try next.state.database.copiedDays(.sessions, after: 0).days.isEmpty)
    }

    func testLastCopyKeepsReportedDaysAfterRestart() throws {
        let (server, bookToken, studioToken) = try hub()
        let next = try Book()
        server.tell(encoded(["type": "move_hub", "mac": book]))
        let token = takeOver(next)
        try server.state.database.write(.sessions, mac: studio, day: 1, parts: "[1]")
        copyAll(server, bookToken, next, "")
        send(server, bookToken, "POST", "/hub/hand-over", ["origin": origin, "token": token])
        let body: [String: Any] = ["protocol": 1, "now": now, "name": "Studio", "is_all": true]
        XCTAssertEqual(send(next, studioToken, "PUT", "/state", body).status, 200)
        try next.state.database.write(.usage, mac: studio, day: 20000, parts: "[2]")
        try next.state.database.write(.sessions, mac: studio, day: 1, parts: "[]")
        try server.state.database.write(.sessions, mac: studio, day: 2, parts: "[3]")
        try server.state.database.write(.usage, mac: studio, day: 20001, parts: "[4]")
        let restarted = try Book(database: next.state.database)
        copyAll(server, bookToken, restarted, "&since=\(now)")
        XCTAssertEqual(try restarted.state.database.copiedDays(.usage, after: 0).days.map(\.parts), ["[2]", "[4]"])
        XCTAssertEqual(try restarted.state.database.copiedDays(.sessions, after: 0).days.map(\.parts), ["[3]"])
    }

    func testLastCopyRemovesRevokedMacAfterRestart() throws {
        let (server, bookToken, studioToken) = try hub()
        let next = try Book()
        server.tell(encoded(["type": "move_hub", "mac": book]))
        let token = takeOver(next)
        copyAll(server, bookToken, next, "")
        XCTAssertEqual(send(server, studioToken, "DELETE", "").status, 200)
        send(server, bookToken, "POST", "/hub/hand-over", ["origin": origin, "token": token])
        let restarted = try Book(database: next.state.database)
        copyAll(server, bookToken, restarted, "&since=\(now)")
        XCTAssertEqual(updates(restarted, studio, studioToken).status, 401)
        XCTAssertEqual(updates(restarted, mini, token).status, 200)
    }

    func testLastListRollsBackAndRetries() throws {
        let (server, bookToken, studioToken) = try hub()
        let next = try Book()
        server.tell(encoded(["type": "move_hub", "mac": book]))
        _ = takeOver(next)
        copyAll(server, bookToken, next, "")
        XCTAssertEqual(send(server, studioToken, "DELETE", "").status, 200)
        let db = next.state.database.connection
        let page = try HubArchive(phone: false, usage: [.init(mac: mini, day: 1, parts: "[1]")]).reply().body
        try db.script("CREATE TRIGGER fail BEFORE INSERT ON usage WHEN NEW.day = 1 BEGIN SELECT RAISE(ABORT, 'full'); END")
        XCTAssertThrowsError(try next.state.takePage(page, firstFrom: mini))
        XCTAssertEqual(try count(next, "device"), 2)
        XCTAssertNotNil(next.state.others[studio])
        XCTAssertEqual(try next.state.database.copiedDays(.usage, after: 0).days.map(\.mac), [studio])
        try db.script("DROP TRIGGER fail")
        for _ in 0..<2 { try next.state.takePage(page, firstFrom: mini) }
        XCTAssertEqual(updates(next, studio, studioToken).status, 401)
        XCTAssertEqual(try count(next, "usage"), 2)
    }

    func testLastCopyKeepsPairingAfterRestart() throws {
        let (server, bookToken, studioToken) = try hub()
        let next = try Book()
        server.tell(encoded(["type": "move_hub", "mac": book]))
        _ = takeOver(next)
        copyAll(server, bookToken, next, "")
        let paired = connect(next, studio, "Office")
        let restarted = try Book(database: next.state.database)
        copyAll(server, bookToken, restarted, "&since=\(now)")
        XCTAssertEqual(updates(restarted, studio, studioToken).status, 401)
        XCTAssertEqual(updates(restarted, studio, paired).status, 200)
    }

    func testNobodyElseGetsTheHistory() throws {
        let (server, bookToken, studioToken) = try hub()
        func archive(_ token: String) -> TestServer.Got { send(server, token, "GET", "/hub/archive") }
        XCTAssertEqual(archive(bookToken).refusal, "409 not_moving")
        server.tell(encoded(["type": "move_hub", "mac": book]))
        XCTAssertEqual(archive(bookToken).status, 200)
        XCTAssertEqual(archive(studioToken).refusal, "409 not_moving")
        let offer = ["origin": origin, "token": "x"]
        XCTAssertEqual(send(server, studioToken, "POST", "/hub/hand-over", offer).refusal, "409 not_moving")
        let plain = ["origin": "http://a", "token": "x"]
        XCTAssertEqual(send(server, bookToken, "POST", "/hub/hand-over", plain).status, 400)
        XCTAssertNil(server.state.hubPhase.destination)
    }

    func testAMoveThatFailsLeavesTheHubWhereItIs() throws {
        let (server, bookToken, studioToken) = try hub()
        func ask(_ mac: String) -> TestServer.Got { send(server, bookToken, "PUT", "/hub", ["mac": mac]) }
        XCTAssertEqual(ask(studio).refusal, "409 offline")
        XCTAssertEqual(ask(mini).refusal, "404 not_found")
        updates(server, studio, studioToken)
        report(server, studioToken, "Studio", 0, false)
        XCTAssertEqual(ask(book).refusal, "409 old_version")
        report(server, studioToken, "Studio", 0, true)
        XCTAssertEqual(ask(book).status, 200)
        XCTAssertEqual(ask(book).refusal, "409 moving")

        send(server, bookToken, "POST", "/hub/give-up", ["message": "No address."])
        var news = updates(server, studio, studioToken).body
        XCTAssertEqual(news["move"]["problem"].text, "No address.")
        XCTAssertEqual(ask(book).status, 200)
        server.now += moveWithin
        news = updates(server, book, bookToken).body
        XCTAssertEqual(news["take_over"], object(false))
        XCTAssertTrue(news["move"]["problem"] is String)

        // What was copied is dropped, but not the readings.
        let next = try Book()
        _ = takeOver(next)
        XCTAssertEqual(try count(next, "device"), 1)
        try next.state.stopTakingOver()
        XCTAssertEqual(try count(next, "device"), 0)
    }

    func testTheWayToTheNewHubIsKeptUntilItIsNotNeeded() throws {
        let (server, bookToken, _) = try hub()
        server.tell(encoded(["type": "move_hub", "mac": book]))
        send(server, bookToken, "POST", "/hub/hand-over", ["origin": origin, "token": "secret"])
        func tells(_ forwards: Bool) throws -> Bool {
            server.state.hubPhase = .here
            _ = server.sent()
            try server.state.findMoved(forwards: forwards, now: now)
            return server.sent().contains { $0["type"].text == "moved" }
        }
        // The app ended before it could connect.
        XCTAssertTrue(try tells(false))
        XCTAssertTrue(try tells(true))
        server.tell(#"{"type":"followed"}"#)
        XCTAssertFalse(try tells(true))
        XCTAssertNotNil(server.state.hubPhase.destination)
        XCTAssertEqual(try count(server, "device"), 2)
        try server.state.findMoved(forwards: true, now: now + forwardFor)
        XCTAssertEqual(try count(server, "device"), 0)
        // It is a hub of its own again.
        server.state.hubPhase = .here
        try server.state.findMoved(forwards: false, now: now)
        XCTAssertNil(server.state.hubPhase.destination)
        XCTAssertEqual(try count(server, "moved"), 0)
    }

    func testTheNameThatWasChosenLastCounts() throws {
        let (server, bookToken, studioToken) = try hub()
        func name(_ mac: String, _ name: String) -> Int {
            send(server, bookToken, "PUT", "/name", ["mac": mac, "name": name]).status
        }
        XCTAssertEqual(name(studio, "Desk"), 200)
        let own = updates(server, studio, studioToken).body["own"]
        XCTAssertEqual(own, object(["name": "Desk", "named_at": now] as [String: Any]))
        // It hasn't heard of that yet.
        report(server, studioToken, "Studio", 0, true)
        XCTAssertEqual(server.state.others[studio]?.name.name, "Desk")
        report(server, studioToken, "Office", now + 5, true)
        XCTAssertEqual(server.state.others[studio]?.name.name, "Office")
        XCTAssertEqual(name(studio, "Desk"), 200)
        XCTAssertEqual(server.state.others[studio]?.name.namedAt, now + 6)

        _ = server.sent()
        XCTAssertEqual(name(mini, "Hub"), 200)
        XCTAssertTrue(server.sent().contains(object(["type": "renamed", "name": "Hub", "named_at": now] as [String: Any])))
        XCTAssertEqual(updates(server, studio, studioToken).body["macs"][0]["name"].text, "Hub")
        XCTAssertEqual(name(studio, " \n"), 400)
        XCTAssertEqual(name("x", "X"), 404)
    }

    func testMacBodiesFromAnEarlierClient() throws {
        let server = try TestServer()
        server.tell(#"{"type":"pair_start","mac":true}"#)
        let code = try XCTUnwrap(server.sent().first { $0["type"].text == "pairing" })["code"].text
        let pair = #"{"protocol":1,"code":"\#(code)","mac":{"id":"\#(book)","name":"Book"},"named_at":7}"#
        let paired = server.send("POST", "/api/v1/mac/pair", [("host", TestServer.remote)], pair).body
        let token = paired["token"].text
        XCTAssertEqual(paired, json(#"{"token":"\#(token)","mac":{"id":"\#(mini)","name":"Test Mac"}}"#))
        let headers = [("host", TestServer.remote), ("authorization", "Bearer \(token)")]
        let invitation = server.send("POST", "/api/v1/mac/invite", headers, "{}").body
        XCTAssertEqual(invitation, json(#"{"code":"\#(invitation["code"].text)","expires_at":\#(now + 600)}"#))
        report(server, token, "Book", 7, true)
        updates(server, book, token)
        for (method, path, body) in [
            ("PUT", "/name", #"{"mac":"\#(book)","name":"Desk"}"#),
            ("PUT", "/hub", #"{"mac":"\#(book)"}"#),
            ("POST", "/hub/give-up", #"{"message":"Expired."}"#),
            ("PUT", "/hub", #"{"mac":"\#(book)"}"#),
            ("POST", "/hub/hand-over", #"{"origin":"https://book.example.ts.net:8443","token":"t"}"#)
        ] {
            let answer = server.send(method, "/api/v1/mac" + path, headers, body)
            XCTAssertEqual(answer.status, 200)
            XCTAssertEqual(answer.body, json("{}"))
        }
        let moved = updates(server, book, token)
        let hub = #"{"id":"\#(book)","name":"Desk","origin":"https://book.example.ts.net:8443"}"#
        XCTAssertEqual(moved.body, json(#"{"code":"moved","error":"The hub is another Mac now.","hub":\#(hub)}"#))
    }

    func testAnyMacCanInviteAnother() throws {
        let (server, bookToken, _) = try hub()
        server.tell(#"{"type":"pair_start","can_change":true}"#)
        _ = server.sent()
        var got = send(server, bookToken, "POST", "/invite").body
        XCTAssertEqual(got["expires_at"], object(now + 600))
        XCTAssertTrue(server.sent().contains(object(["type": "pairing", "ended": "cancelled"])))
        func pair(_ code: String) -> Int {
            let mac = ["id": "9c2f6f0e-4444-4c55-8a7b-0d5c1c1f2a14", "name": "Air"]
            let body = encoded(["protocol": 1, "code": code, "mac": mac] as [String: Any])
            return server.send("POST", "/api/v1/mac/pair", [("host", TestServer.remote)], body).status
        }
        XCTAssertEqual(pair(got["code"].text), 200)
        got = send(server, bookToken, "POST", "/invite").body
        send(server, bookToken, "DELETE", "/invite")
        XCTAssertEqual(pair(got["code"].text), 410)
    }
}

/// What needs no requests: the copy itself.
final class HubArchiveTests: XCTestCase {
    private func state(_ id: String) throws -> ServerState {
        ServerState(database: try .inMemory(), macID: id, name: LinkOwnName(name: "Mac", namedAt: 0), port: nil)
    }

    private func decode(_ text: String) throws -> HubArchive { try HubArchive(page: Data(text.utf8)) }

    func testAPageLooksAsEarlierVersionsWriteIt() throws {
        let page = """
        {"phone":true,"macs":[{"id":"\(studio)","name":"Studio","named_at":5,"token_hash":"ab","created_at":1,"last_seen_at":2}],
         "samples":[["claude:a","weekly","\(studio)",10,42.5,100.0,null,604800,null]],
         "usage":[["\(studio)",20000,[["new tool",1.5,18446744073709551615,null,true,{"a":"/"}]]],["x",1,[]]],"next":null}
        """
        let archive = try decode(page)
        XCTAssertEqual(archive.samples.first?.sample, Sample(fetchedAt: 10, used: 42.5, limit: 100, windowSeconds: 604800))
        XCTAssertEqual(archive.usage.map(\.parts), [#"[["new tool",1.5,18446744073709551615,null,true,{"a":"/"}]]"#, "[]"])
        XCTAssertNil(archive.next)
        let reply = try archive.reply()
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(reply.headers["content-type"], "application/json; charset=utf-8")
        XCTAssertEqual(json(reply.body), json(page))
        XCTAssertEqual(try decode(String(decoding: reply.body, as: UTF8.self)), archive)

        let empty = try HubArchive(phone: false, next: "u.0").reply()
        XCTAssertEqual(json(empty.body), json(#"{"phone":false,"macs":[],"samples":[],"usage":[],"next":"u.0"}"#))
    }

    func testAPageThatIsWrongIsRefused() {
        for samples in [#"["a","w","m",1,1,1,null,null]"#, #"["a","w","m",1,1,1,null,null,null,null]"#] {
            XCTAssertThrowsError(try decode(#"{"phone":true,"macs":[],"samples":[\#(samples)],"usage":[],"next":null}"#))
        }
        for usage in [#"["m",1]"#, #"[1,1,[]]"#, #"["m",1.5,[]]"#] {
            XCTAssertThrowsError(try decode(#"{"phone":true,"macs":[],"samples":[],"usage":[\#(usage)],"next":null}"#))
        }
    }

    func testReadingsAndMacsAreCopiedInPieces() throws {
        let from = try state(mini)
        let token = Secret.hash("token")
        try from.database.add(
            Device(id: Secret.uuid(), name: "Studio", namedAt: Int.max, mac: studio, createdAt: 1, lastSeenAt: Int.min), tokenHash: token)
        try from.database.connection.transaction {
            for time in 1...(Database.samplesAtOnce + 1) {
                try from.database.store(
                    account: "claude:a", resource: "weekly", mac: studio, Sample(fetchedAt: time, used: 1, limit: 100), onConflict: .keep)
            }
        }
        let first = try from.database.copiedSamples(after: (0, 0), since: Int.min)
        XCTAssertEqual(first.samples.count, Database.samplesAtOnce)
        let next = try XCTUnwrap(first.next)
        let second = try from.database.copiedSamples(after: next, since: Int.min)
        XCTAssertEqual(second.samples.count, 1)
        XCTAssertNil(second.next)

        let to = try state(book)
        var archive = HubArchive(phone: true, next: "u.0")
        archive.macs = try from.database.copiedMacs()
        archive.samples = first.samples + second.samples
        let page = try archive.reply().body
        for _ in 0..<2 { try to.takePage(page, firstFrom: mini) }
        XCTAssertEqual(try to.database.devices().map(\.mac), [studio])
        XCTAssertEqual(try to.database.device(tokenHash: token)?.namedAt, Int.max)
        XCTAssertEqual(try to.database.connection.first("SELECT count(*) FROM sample") { try $0.int(0) }, Database.samplesAtOnce + 1)
        XCTAssertTrue(to.events.isEmpty)
        // Times from another Mac may be anything.
        let device = try XCTUnwrap(to.database.devices().first)
        XCTAssertTrue(try to.database.saw(device, now: now))
        try to.rename(mac: studio, "Desk", namedAt: nil, now: now)
        XCTAssertEqual(to.others[studio]?.name, LinkOwnName(name: "Desk", namedAt: Int.max))

        to.events = []
        XCTAssertThrowsError(try to.takePage(Data("{}".utf8), firstFrom: nil))
        XCTAssertTrue(to.events.isEmpty)
    }

    func testDaysOfUsageAreCopiedInPieces() throws {
        let from = try state(mini)
        let long = #"[""# + String(repeating: "x", count: StoredSharedNews.longest / 2) + #""]"#
        for (revision, parts) in [long, "not JSON", long, "[]", "[1]", "{}"].enumerated() {
            try from.database.connection.run(
                "INSERT INTO usage(mac, day, parts, revision) VALUES ('m', ?1, ?2, ?1)", [revision + 1, parts])
        }
        let first = try from.database.copiedDays(.usage, after: 0)
        XCTAssertEqual(first.days.map(\.day), [1, 2, 3])
        XCTAssertEqual(first.days[1].parts, "[]")
        XCTAssertEqual(first.next, 3)
        let rest = try from.database.copiedDays(.usage, after: 3)
        XCTAssertEqual(rest.days.map(\.parts), ["[1]", "{}"])
        XCTAssertNil(rest.next)
    }

    func testAMoveOnlyStartsToAMacThatCanAndEndsByItself() throws {
        let server = try state(mini)
        var other = OtherMac()
        other.askedAt = now
        server.others[book] = other
        server.moveHubFromHere(to: book, now: now)
        XCTAssertEqual(server.hubPhase.shown?.problem, Failure.oldVersion.text)
        server.others[book]?.canMove = true
        try server.moveHub(to: book, now: now)
        let id = server.hubPhase.shown?.id
        XCTAssertTrue(server.isNextHub(book))
        server.moveHubFromHere(to: book, now: now)
        XCTAssertEqual(server.hubPhase.shown?.id, id, "already moving")
        server.settleMove(now: now + moveWithin - 1)
        XCTAssertTrue(server.isNextHub(book))
        server.settleMove(now: now + moveWithin)
        XCTAssertFalse(server.isNextHub(book))
        XCTAssertNotNil(server.hubPhase.shown?.problem)
    }
}
