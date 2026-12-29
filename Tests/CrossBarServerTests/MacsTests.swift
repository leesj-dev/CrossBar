import CrossBarMessages
import Foundation
import XCTest
@testable import CrossBarServer

private let mac = TestServer.mac
private let mini = "9c2f6f0e-1111-4c55-8a7b-0d5c1c1f2a11"
private let book = "9c2f6f0e-2222-4c55-8a7b-0d5c1c1f2a12"
private let team = "codex:99aabbccddeeff00"
private let changeID = TestServer.id
private let now = TestServer.now
private let work = "claude:0123456789abcdef"
private let personal = "claude:fedcba9876543210"

private func encoded(_ value: Any) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]), as: UTF8.self)
}

private func object(_ value: Any) -> NSObject { json(encoded(value)) }

private func count(_ value: NSObject) -> Int { (value as? [NSObject])?.count ?? -1 }

/// A connected Mac.
private struct Guest {
    var id: String
    var token: String

    static func connect(_ server: TestServer, _ id: String, _ name: String) throws -> Guest {
        let got = pair(server, code(server), id, name)
        XCTAssertEqual(got.status, 200)
        XCTAssertEqual(got.body["mac"], object(["id": mac, "name": "Test Mac"]))
        return Guest(id: id, token: got.body["token"].text)
    }

    @discardableResult
    func send(_ server: TestServer, _ method: String, _ path: String, _ body: String) -> TestServer.Got {
        server.send(method, "/api/v1/mac\(path)", [("host", TestServer.remote), ("authorization", "Bearer \(token)")], body)
    }

    @discardableResult
    func report(_ server: TestServer, _ parts: [String: Any]) -> TestServer.Got {
        var parts = parts
        parts["protocol"] = 1
        if parts["now"] == nil { parts["now"] = server.now }
        if parts["name"] == nil { parts["name"] = "Mac mini" }
        return send(server, "PUT", "/state", encoded(parts))
    }

    /// Asks for news, as the connection does.
    @discardableResult
    func updates(_ server: TestServer, _ after: String = "") -> TestServer.Got {
        server.state.isWaiting(mac: id, now: server.now)
        return send(server, "GET", "/updates?after=\(after)", "")
    }

    func wish(_ server: TestServer, _ change: String, _ target: String, _ app: String, _ account: String) -> TestServer.Got {
        send(server, "PUT", "/changes/\(change)", encoded(["mac": target, "app": app, "account_id": account]))
    }

    @discardableResult
    func progress(_ server: TestServer, _ request: String, _ body: Any) -> TestServer.Got {
        send(server, "POST", "/requests/\(request)", encoded(body))
    }
}

private func code(_ server: TestServer) -> String {
    _ = server.sent()
    server.tell(#"{"type":"pair_start","mac":true}"#)
    let sent = server.sent()
    XCTAssertEqual(sent[0]["mac"], object(true))
    XCTAssertEqual(sent[0]["can_change"], object(false))
    return sent[0]["code"].text
}

private func pair(_ server: TestServer, _ code: String, _ id: String, _ name: String) -> TestServer.Got {
    let body = encoded(["protocol": 1, "code": code, "mac": ["id": id, "name": name]] as [String: Any])
    return server.send("POST", "/api/v1/mac/pair", [("host", TestServer.remote)], body)
}

private func account(_ key: String, _ name: String, _ used: Int, _ at: Int) -> [String: Any] {
    [
        "key": key, "provider": String(key.prefix { $0 != ":" }), "provider_name": "P", "name": name, "fetched_at": at,
        "expires_at": at &+ 600,
        "resources": ["weekly": [
            "kind": "consumption", "unit": "percent", "used": used, "limit": 100, "remaining": 100 - used,
            "utilization": Double(used) / 100, "windowSeconds": 604800
        ] as [String: Any]]
    ]
}

private func seats() -> [String: Any] {
    ["apps": [[
        "app": "codex", "presence": "inUse", "current": ["codex:00112233445566aa"], "ready": ["codex:00112233445566aa", team],
        "effect": "restartsApp"
    ] as [String: Any]]]
}

/// A Mac that has reported and is online.
private func miniMac(_ server: TestServer) throws -> Guest {
    let guest = try Guest.connect(server, mini, "Mac mini")
    let got = guest.report(server, ["is_all": true, "accounts": [account(team, "Team", 20, now)], "seats": seats()])
    XCTAssertEqual(got.status, 200)
    guest.updates(server)
    _ = server.sent()
    return guest
}

private func lastMacs(_ server: TestServer) -> NSObject {
    server.sent().last { $0["type"].text == "macs" } ?? NSNull()
}

/// Connects a Mac without the network, for a server that refuses to pair one.
private func connectDirectly(_ server: TestServer, _ token: String) throws {
    let device = Device(id: Secret.uuid(), name: "Mac mini", mac: mini, createdAt: now, lastSeenAt: now)
    try server.state.database.add(device, tokenHash: Secret.hash(token))
    try server.state.knowMacs()
}

final class MacsTests: XCTestCase {
    func testACodeForAMacConnectsOnlyAMac() throws {
        let server = try TestServer()
        let forMac = code(server)
        XCTAssertEqual(server.enter(forMac).refusal, "403 wrong_code", "a phone")
        let guest = try Guest.connect(server, mini, "Mac mini")
        let sent = server.sent()
        XCTAssertEqual(sent[0], object(["type": "pairing", "ended": "used"]))
        XCTAssertEqual(sent[1]["devices"][0]["mac"].text, mini)
        XCTAssertFalse(sent.description.contains(guest.token))

        let forPhone = server.code(canChange: true)
        XCTAssertEqual(pair(server, forPhone, book, "MacBook").refusal, "403 wrong_code")

        let own = code(server)
        XCTAssertEqual(pair(server, own, mac.uppercased(), "Same").refusal, "409 same_mac")
        let other = encoded(["protocol": 2, "code": own, "mac": ["id": book, "name": "B"]] as [String: Any])
        let got = server.send("POST", "/api/v1/mac/pair", [("host", TestServer.remote)], other)
        XCTAssertEqual(got.refusal, "409 other_version")
        for (id, name) in [("x", "B"), (book, " \n")] {
            XCTAssertEqual(pair(server, own, id, name).refusal, "400 bad_request")
        }
        XCTAssertEqual(pair(server, own, book, "MacBook").status, 200, "none of these used the code up")
    }

    func testAPhoneAndAMacCannotUseEachOthersToken() throws {
        let server = try TestServer()
        let guest = try miniMac(server)
        let cookie = server.pair(canChange: true)
        let parts = cookie.split(separator: "=")
        let asCookie = cookie.replacingOccurrences(of: String(parts[1]), with: guest.token)
        XCTAssertEqual(server.get("/api/v1/apps", asCookie).refusal, "401 not_paired")
        let phone = Guest(id: mini, token: String(parts[1]))
        for (method, path) in [("GET", "/updates"), ("PUT", "/state"), ("GET", "/usage"), ("PUT", "/usage"), ("DELETE", "")] {
            XCTAssertEqual(phone.send(server, method, path, "{}").refusal, "401 not_paired", path)
        }
        let got = server.send("GET", "/api/v1/mac/updates", [("host", TestServer.remote)])
        XCTAssertEqual(got.refusal, "401 not_paired")
    }

    func testBrowsersAndUnknownHostsGetNothing() throws {
        let server = try TestServer()
        let guest = try miniMac(server)
        let token = "Bearer \(guest.token)"
        for extra in [("origin", "https://test-mac.example.ts.net:8443"), ("sec-fetch-site", "same-origin")] {
            let headers = [("host", TestServer.remote), ("authorization", token), extra]
            for path in ["/api/v1/mac/updates", "/api/v1/mac/pair"] {
                let got = server.send(path.hasSuffix("pair") ? "POST" : "GET", path, headers, "{}")
                XCTAssertEqual(got.refusal, "403 forbidden_origin")
            }
        }
        let got = server.send("GET", "/api/v1/mac/updates", [("host", "evil.example"), ("authorization", token)])
        XCTAssertEqual(got.refusal, "403 forbidden_host")
        for (method, path) in [("GET", "/state"), ("POST", "/updates"), ("GET", "/requests/a")] {
            XCTAssertEqual(guest.send(server, method, path, "").refusal, "405 method_not_allowed")
        }
        for path in ["/", "/requests/", "/requests/a/b", "/changes/", "/x"] {
            XCTAssertEqual(guest.send(server, "GET", path, "").refusal, "404 unknown_path", path)
        }
    }

    func testUsageGoesToEveryOtherMac() throws {
        let server = try TestServer()
        let guest = try miniMac(server)
        let other = try Guest.connect(server, book, "MacBook")
        // The app is only told parts that this version can read.
        func part(_ model: String) -> [Any] { [20450 * 86_400, "codex", model, "", 1, 1, 1, 0, 0, 0.5, 1, 2] }
        func used(_ parts: [Any]) -> [String: Any] { ["days": [[20450, parts] as [Any]], "all_days": [20450]] }
        func news(_ sent: [NSObject]) -> [NSObject] { sent.filter { $0["type"].text == "usage" } }

        let before = other.updates(server).body
        _ = server.sent()
        XCTAssertEqual(guest.send(server, "PUT", "/usage", encoded(used([part("m")]))).status, 200)
        var told = news(server.sent())
        XCTAssertEqual(told.count, 1)
        XCTAssertEqual(told.first?["days"], object([["mac": mini, "day": 20450, "parts": [part("m")]] as [String: Any]]))

        let after = other.updates(server, before["version"].text).body
        XCTAssertNotEqual(after["usage"], before["usage"], "it hears about it")
        var own = used([part("own")])
        own["type"] = "usage"
        server.tell(encoded(own))
        XCTAssertEqual(news(server.sent()), [], "the app knows its own")
        var got = other.send(server, "GET", "/usage?after=\(after["usage"].text)", "").body
        XCTAssertEqual(got["is_all"], object(false))
        XCTAssertEqual(got["is_last"], object(true))
        XCTAssertEqual(got["days"], object([["mac": mac, "day": 20450, "parts": [part("own")]] as [String: Any]]))
        got = other.send(server, "GET", "/usage", "").body
        XCTAssertEqual(got["is_all"], object(true))
        XCTAssertEqual(count(got["days"]), 2)

        for bad in ["", "{}", #"{"days":[[1,2]],"all_days":[]}"#] {
            XCTAssertEqual(guest.send(server, "PUT", "/usage", bad).refusal, "400 bad_request")
        }
        guest.send(server, "DELETE", "", "")
        told = news(server.sent())
        XCTAssertEqual(told.first?["days"], object([["mac": mini, "day": 20450, "parts": [Any]()] as [String: Any]]))
    }

    func testSessionsGoToTheOtherMacsAndAreForgottenWhenNoneCanConnect() throws {
        let server = try TestServer()
        let other = try Guest.connect(server, mini, "Mac mini")
        let sessions = #"{"days":[[7,[["codex","a","Title","/work",1,false]]]],"all_days":[7]}"#
        let before = other.updates(server).body
        _ = server.sent()
        XCTAssertEqual(other.send(server, "PUT", "/sessions", sessions).status, 200)
        let sent = server.sent()
        XCTAssertEqual(sent.map { $0["type"].text }, ["sessions"])
        XCTAssertEqual(sent.first?["days"][0]["mac"].text, mini)

        server.tell(#"{"type":"sessions","days":[[7,[["codex","b","Own","/own",2,false]]]],"all_days":[7]}"#)
        let after = other.updates(server).body
        XCTAssertNotEqual(after["sessions"], before["sessions"])
        XCTAssertEqual(after["usage"], before["usage"], "the two are apart")
        XCTAssertEqual(other.send(server, "GET", "/sessions", "").body["days"][0]["mac"].text, mac)

        _ = server.sent()
        other.report(server, ["sessions_wanted": 200])
        XCTAssertEqual(server.sent().first { $0["type"].text == "sessions_wanted" }?["count"], object(200))
        server.tell(#"{"type":"sessions_wanted","count":300}"#)
        other.report(server, ["sessions_wanted": 100])
        XCTAssertEqual(other.updates(server).body["sessions_wanted"], object(300), "the most anyone wanted")

        try server.state.database.keep(.sessions, of: [])
        let news: LinkDaysNews<LinkSession> = try server.state.database.news(.sessions, for: "", after: "").shown()
        XCTAssertEqual(news.days.flatMap(\.parts), [])
    }

    func testEachSideCanBeOff() throws {
        // A phone that was connected, to be known to servers that can't connect one.
        let both = try TestServer()
        let cookie = both.pair(canChange: true)
        let phoneToken = String(cookie.split(separator: "=")[1])
        let phone = try XCTUnwrap(both.state.database.device(tokenHash: Secret.hash(phoneToken)))
        let guest = Guest(id: mini, token: "a-token")

        let noMacs = try TestServer(macs: false)
        try connectDirectly(noMacs, guest.token)
        try noMacs.state.database.add(phone, tokenHash: Secret.hash(phoneToken))
        XCTAssertEqual(guest.updates(noMacs).refusal, "403 macs_off")
        XCTAssertEqual(noMacs.get("/api/v1/apps", cookie).status, 200)

        let noPhones = try TestServer(phones: false)
        try connectDirectly(noPhones, guest.token)
        try noPhones.state.database.add(phone, tokenHash: Secret.hash(phoneToken))
        XCTAssertEqual(guest.updates(noPhones).status, 200)
        for path in ["/", "/api/v1/apps"] {
            XCTAssertEqual(noPhones.get(path, cookie).status, 404)
        }
        XCTAssertEqual(noPhones.enter("x").status, 404)
    }

    func testSessionDemandIsWhatTheMacsThatAreOnWant() throws {
        let server = try TestServer()
        let reader = try Guest.connect(server, mini, "Mini")
        let writer = try Guest.connect(server, book, "Book")
        server.tell(#"{"type":"sessions_wanted","count":200}"#)
        reader.updates(server)
        reader.report(server, ["sessions_wanted": 900])
        reader.report(server, ["name": "Desk"])
        func demand() -> NSObject { writer.updates(server).body["sessions_wanted"] }
        XCTAssertEqual(demand(), object(900))
        server.now += 41
        XCTAssertEqual(demand(), object(200))
        reader.updates(server)
        XCTAssertEqual(demand(), object(900))
        reader.report(server, ["sessions_wanted": 300])
        XCTAssertEqual(demand(), object(300))
        reader.report(server, ["is_all": true])
        XCTAssertEqual(demand(), object(200))
    }

    func testEveryoneSeesTheOtherMacs() throws {
        let server = try TestServer()
        let guest = try miniMac(server)
        let other = try Guest.connect(server, book, "MacBook")
        var seen = other.updates(server).body
        XCTAssertEqual(seen["wants_state"], object(true), "it hasn't reported")
        other.report(server, ["accounts": [Any]()])
        seen = other.updates(server).body
        XCTAssertEqual(seen["wants_state"], object(true), "that was only a part")
        XCTAssertEqual(seen["macs"][0]["id"].text, mac)
        XCTAssertEqual(seen["macs"][0]["busy"]["app"].text, "codex")
        XCTAssertEqual(seen["macs"][0]["names"], object([work: "Work", personal: "Personal"]))
        XCTAssertEqual(
            seen["macs"][1],
            object(["id": mini, "name": "Mac mini", "online": true, "apps": seats()["apps"]!, "names": [team: "Team"]] as [String: Any]))
        XCTAssertEqual(count(seen["macs"]), 2, "not itself")
        let own = guest.updates(server).body
        XCTAssertEqual(own["wants_state"], object(false))

        let told = lastMacs(server)
        XCTAssertEqual(count(told["macs"]), 2)
        XCTAssertEqual(told["macs"][0]["id"].text, mini)
        let cookie = server.pair(canChange: false)
        let phone = server.get("/api/v1/apps", cookie).body
        XCTAssertEqual(phone["macs"][0]["id"].text, mac)
        XCTAssertEqual(phone["macs"][1]["name"].text, "Mac mini")
        XCTAssertEqual(phone["macs"][1]["apps"][0]["accounts"][0]["name"].text, "Team")
        XCTAssertEqual(phone["macs"][2]["apps"], object([Any]()))
    }

    func testNewsIsSentOnce() throws {
        let server = try TestServer()
        let guest = try miniMac(server)
        let first = guest.updates(server).body
        let version = first["version"].text
        let got = guest.updates(server, version)
        XCTAssertEqual(got.status, 204)
        XCTAssertEqual(got.reply.body.count, 0)
        server.tell(TestServer.seats.replacingOccurrences(of: "inUse", with: "unused"))
        let second = guest.updates(server, version)
        XCTAssertEqual(second.status, 200)
        XCTAssertNotEqual(second.body["version"], first["version"])
        _ = server.sent()
        server.tell(TestServer.seats.replacingOccurrences(of: "inUse", with: "unused"))
        XCTAssertEqual(server.sent(), [], "nor is the app told twice")
    }

    func testDefaultMacOnlineTimeIsFortySeconds() {
        XCTAssertEqual(ServerTiming().macOnlineFor, 40)
    }

    func testAMacThatStopsAskingIsOff() throws {
        let server = try TestServer()
        let guest = try miniMac(server)
        let cookie = server.pair(canChange: true)
        server.now += 39
        XCTAssertEqual(server.wish(changeID, cookie, "codex", team).status, 202, "this Mac")
        let id = changeID.replacingOccurrences(of: "4a", with: "5a")
        func wish() -> TestServer.Got {
            server.write("PUT", "/api/v1/changes/\(id)", cookie, encoded(["mac": mini, "app": "codex", "account_id": team]))
        }
        server.now += 1
        XCTAssertEqual(wish().refusal, "409 offline")
        let phone = server.get("/api/v1/apps", cookie).body
        XCTAssertEqual(phone["macs"][1]["online"], object(false))
        XCTAssertTrue(phone["macs"][1]["last_seen_at"] is String)
        XCTAssertEqual(phone["macs"][1]["apps"][0]["app"].text, "codex", "as it was")
        let told = lastMacs(server)
        XCTAssertEqual(told["macs"][0]["last_seen_at"], object(now))
        guest.updates(server)
        XCTAssertEqual(lastMacs(server)["macs"][0]["online"], object(true))
        XCTAssertEqual(wish().status, 202)
    }

    func testAChangeFromAPhoneRunsOnTheOtherMac() throws {
        let server = try TestServer()
        let guest = try miniMac(server)
        let other = try Guest.connect(server, book, "MacBook")
        let cookie = server.pair(canChange: true)
        _ = server.sent()
        let body = encoded(["mac": mini, "app": "codex", "account_id": team, "confirmed_sessions": 2] as [String: Any])
        let path = "/api/v1/changes/\(changeID)"
        XCTAssertEqual(server.write("PUT", path, cookie, body).status, 202)
        let sent = server.sent()
        XCTAssertTrue(sent.allSatisfy { $0["type"].text != "request" }, "this Mac has nothing to do: \(sent)")
        XCTAssertEqual(
            guest.updates(server).body["requests"],
            object([["id": changeID, "kind": "change", "app": "codex", "account": team, "confirmed_sessions": 2] as [String: Any]]))
        XCTAssertEqual(other.updates(server).body["requests"], object([Any]()))
        let start = ["status": "started"]
        XCTAssertEqual(other.progress(server, changeID, start).refusal, "409 too_late", "it isn't its own")
        XCTAssertEqual(guest.progress(server, changeID, start).status, 200)
        XCTAssertEqual(guest.progress(server, changeID, start).refusal, "409 too_late", "once")
        func state() -> String { server.get(path, cookie).body["state"].text }
        XCTAssertEqual(state(), "running")
        let done = ["status": "done"]
        other.progress(server, changeID, done)
        XCTAssertEqual(state(), "running")
        XCTAssertEqual(guest.progress(server, changeID, done).status, 200)
        XCTAssertEqual(state(), "done")
        for body in [[Any]() as Any, [String: Any](), ["status": "x"]] {
            XCTAssertEqual(guest.progress(server, changeID, body).refusal, "400 bad_request")
        }
    }

    func testAChangeThatWaitedTooLongNeverStarts() throws {
        let server = try TestServer()
        let guest = try miniMac(server)
        let other = try Guest.connect(server, book, "MacBook")
        XCTAssertEqual(other.wish(server, changeID, mini, "codex", team).status, 202)
        server.now += 32
        XCTAssertEqual(guest.progress(server, changeID, ["status": "started"]).refusal, "409 too_late")
        XCTAssertEqual(other.updates(server).body["changes"][0]["state"].text, "expired")
        XCTAssertEqual(guest.updates(server).body["requests"], object([Any]()))
    }

    func testMacsChangeEachOther() throws {
        let server = try TestServer()
        let guest = try miniMac(server)
        // To this Mac.
        func wish(_ id: String, _ app: String, _ account: String) -> TestServer.Got { guest.wish(server, id, mac, app, account) }
        let other = changeID.replacingOccurrences(of: "4a", with: "5a")
        XCTAssertEqual(wish(changeID, "claudeApp", personal).status, 202)
        var sent = server.sent()
        XCTAssertEqual(sent.first?["type"].text, "request")
        XCTAssertEqual(sent.first?["account"].text, personal)
        XCTAssertEqual(wish(changeID, "claudeApp", personal).status, 200)
        sent = server.sent()
        XCTAssertEqual(sent, [], "sent once")
        for (id, app, account, expected) in [
            (changeID, "codex", team, "409 id_reused"),
            (other, "claudeApp", personal, "409 busy"),
            (other, "claudeCode", personal, "422 not_ready"),
            (other, "cursor", personal, "404 not_found"),
            ("x", "codex", team, "400 bad_request")
        ] {
            XCTAssertEqual(wish(id, app, account).refusal, expected, app)
        }
        server.tell(#"{"type":"started","id":"\#(changeID)"}"#)
        server.tell(#"{"type":"result","id":"\#(changeID)","status":"failed","message":"No."}"#)
        XCTAssertEqual(guest.updates(server).body["changes"][0]["message"].text, "No.")
        let cookie = server.pair(canChange: true)
        let got = server.wish(changeID, cookie, "claudeApp", personal)
        XCTAssertEqual(got.refusal, "409 id_reused", "a phone's is another")

        // From this Mac's own panel.
        func ask(_ id: String, _ app: String) -> NSObject {
            _ = server.sent()
            server.tell(#"{"type":"change","id":"\#(id)","mac":"\#(mini)","app":"\#(app)","account_id":"\#(team)"}"#)
            return lastMacs(server)["changes"]
        }
        XCTAssertEqual(ask(other, "codex")[0]["state"].text, "waiting")
        XCTAssertEqual(guest.updates(server).body["requests"][0]["id"].text, other)
        let third = changeID.replacingOccurrences(of: "4a", with: "6a")
        // An app that the other Mac doesn't have. The app's messages can't name one that doesn't exist at all.
        let changes = ask(third, "claudeApp")
        XCTAssertEqual(changes[1]["state"].text, "failed")
        XCTAssertTrue(changes[1]["message"] is String)
    }

    func testTheLastReadingOfAnAccountCounts() throws {
        let server = try TestServer()
        let guest = try miniMac(server)
        let cookie = server.pair(canChange: true)
        func limits() -> [[NSObject]] {
            let accounts = server.get("/api/v1/limits?timezone=UTC", cookie).body["accounts"] as? [NSObject] ?? []
            return accounts.map { [$0["account_label"], $0["resources"]["weekly"]["used"]] }
        }
        let first = limits()
        XCTAssertEqual(first.count, 4, "with the account only the other Mac has")
        guard first.count == 4 else { return }
        XCTAssertEqual(first[0][1], object(31))
        XCTAssertEqual(first[3][1], object(20))
        for (at, used) in [(-100, 31), (100, 90)] {
            guest.report(server, ["accounts": [account(work, "Elsewhere", 90, now - 1 + at)]])
            XCTAssertEqual(limits().first, [first[0][0], object(used)])
        }
    }

    func testClockJitterDoesNotDuplicateAReading() throws {
        let server = try TestServer()
        let guest = try Guest.connect(server, mini, "Mac mini")
        for ahead in [300, 301] {
            let got = guest.report(server, ["now": now + ahead, "accounts": [account(team, "Team", 20, now + 300)]])
            XCTAssertEqual(got.status, 200)
        }
        let samples = try server.state.database.samples(account: team, resource: "weekly", from: 0, to: .max)
        XCTAssertEqual(samples.count, 1)
    }

    func testVersionPrecedesBodyValidation() throws {
        let server = try TestServer()
        let body = #"{"protocol":2,"mac":false,"name":false}"#
        let pair = server.send("POST", "/api/v1/mac/pair", [("host", TestServer.remote)], body)
        XCTAssertEqual(pair.refusal, "409 other_version")
        let guest = try Guest.connect(server, mini, "Mac mini")
        XCTAssertEqual(guest.send(server, "PUT", "/state", body).refusal, "409 other_version")
    }

    func testExcessiveSessionCountIsIgnoredInBothDirections() throws {
        let server = try TestServer()
        let guest = try Guest.connect(server, mini, "Mac mini")
        guest.report(server, ["sessions_wanted": 200])
        XCTAssertEqual(guest.report(server, ["sessions_wanted": Int.max, "name": "Renamed"]).status, 200)
        XCTAssertEqual(server.state.others[mini]?.name.name, "Renamed")
        XCTAssertEqual(guest.updates(server).body["sessions_wanted"], object(200))
        let news = MainMacNews(wantsState: false, macs: server.state.macsNews(for: mini, now: now), requests: [],
                               usage: "", sessionsWanted: .max, own: LinkOwnName(name: "Mini", namedAt: 0), takeOver: false)
        let decoded = try JSONDecoder().decode(MainMacNews.self, from: JSONEncoder().encode(news))
        XCTAssertEqual(decoded.sessionsWanted, 0)
    }

    func testAWrongClockIsSetRight() throws {
        let server = try TestServer()
        let guest = try miniMac(server)
        for (ahead, stored) in [(100, now + 100), (3600, now), (-3600, now)] {
            let got = guest.report(server, ["now": now + ahead, "accounts": [account(team, "Team", 20, now + ahead)]])
            XCTAssertEqual(got.status, 200)
            XCTAssertEqual(server.state.others[mini]?.report.accounts.first?.fetchedAt, stored)
        }
        guest.report(server, ["now": Int.min, "accounts": [account(team, "Team", 20, now)]])
    }

    func testAPartThatIsMissingIsUnchangedAndANameCanChange() throws {
        let server = try TestServer()
        let guest = try miniMac(server)
        guest.report(server, ["name": "Mini", "costs": ["claude": [[Double(now), 1.5]]]])
        XCTAssertEqual(try server.state.database.devices().first?.name, "Mini")
        let other = try XCTUnwrap(server.state.others[mini])
        XCTAssertEqual(other.report.accounts.count, 1)
        XCTAssertEqual(other.name.name, "Mini")
        XCTAssertNotNil(other.report.seats)
        XCTAssertEqual(guest.send(server, "PUT", "/state", "{}").refusal, "400 bad_request")
        let newer = encoded(["protocol": 2, "now": now, "name": "Mini"] as [String: Any])
        XCTAssertEqual(guest.send(server, "PUT", "/state", newer).refusal, "409 other_version")
    }

    func testTheSameCostOnTwoMacsCountsOnce() throws {
        let server = try TestServer()
        let guest = try miniMac(server)
        server.tell(#"{"type":"costs","costs":{"claude":[[600,1.0],[1200,2.0]]}}"#)
        guest.report(server, ["costs": ["claude": [[600, 1.0], [1200, 3.0]], "codex": [[600, 1.0]]]])
        let all = server.state.allCosts()
        XCTAssertEqual(all["claude"], [LinkCost(start: 600, dollars: 1), LinkCost(start: 1200, dollars: 5)])
        XCTAssertEqual(all["codex"], [LinkCost(start: 600, dollars: 1)])
    }

    func testARefreshAsksTheMacsThatKnowMore() throws {
        let server = try TestServer()
        let guest = try miniMac(server)
        XCTAssertEqual(server.state.readers(now: now), [mac, mini])
        guest.report(server, ["accounts": [account(work, "Work", 1, now)]])
        XCTAssertEqual(server.state.readers(now: now), [mac])
        guest.report(server, ["accounts": [account(team, "Team", 2, now)]])
        XCTAssertEqual(server.state.readers(now: now + 40), [mac], "it is off")

        let cookie = server.pair(canChange: true)
        XCTAssertEqual(server.write("POST", "/api/v1/limits/refresh?\(TestServer.seoul)", cookie, "").status, 202)
        let requests = guest.updates(server).body["requests"]
        XCTAssertEqual(requests[0]["kind"].text, "refresh")
        let id = requests[0]["id"].text
        func progress(_ status: String) -> Int { guest.progress(server, id, ["status": status]).status }
        XCTAssertEqual(progress("started"), 200)
        server.tell(#"{"type":"result","id":"\#(id)","status":"done"}"#)
        func running() -> Bool { server.state.requests.refresh?.isRunning(now: server.now) == true }
        XCTAssertTrue(running())
        XCTAssertEqual(progress("done"), 200)
        XCTAssertFalse(running())
    }

    func testARemovedMacIsGoneAtOnce() throws {
        let server = try TestServer()
        let first = try miniMac(server)
        let id = try XCTUnwrap(server.state.database.devices().first).id
        _ = server.sent()
        server.tell(#"{"type":"device_remove","id":"\#(id)"}"#)
        XCTAssertEqual(lastMacs(server)["macs"], object([Any]()))
        XCTAssertEqual(first.updates(server).refusal, "401 not_paired")

        // Connected again, and then a second time without leaving.
        let second = try miniMac(server)
        let third = try Guest.connect(server, mini, "Mac mini")
        XCTAssertEqual(try server.state.database.devices().count, 1)
        XCTAssertEqual(second.updates(server).status, 401)
        XCTAssertEqual(third.updates(server).body["wants_state"], object(true))
        XCTAssertEqual(third.send(server, "DELETE", "", "").status, 200)
        XCTAssertEqual(third.updates(server).status, 401)
        XCTAssertTrue(server.state.others.isEmpty)
    }

    func testOneMacAloneHearsNothingOfOthers() throws {
        let server = try TestServer()
        server.tell(TestServer.limits)
        XCTAssertTrue(server.sent().allSatisfy { $0["type"].text != "macs" })
        let got = server.send("GET", "/api/v1/mac/updates", [("host", TestServer.local)])
        XCTAssertEqual(got.status, 401)
    }
}

/// What needs no requests.
final class MacsAloneTests: XCTestCase {
    private func server() throws -> ServerState {
        ServerState(database: try .inMemory(), macID: mac, name: LinkOwnName(name: "Test Mac", namedAt: 0), port: nil)
    }

    func testMacNames() {
        XCTAssertEqual(ServerState.macName("  Mac\u{7} mini\n"), "Mac mini")
        XCTAssertNil(ServerState.macName(" \n"))
        XCTAssertNil(ServerState.macName("\u{1}"))
        XCTAssertEqual(ServerState.macName(String(repeating: "é", count: 150))?.unicodeScalars.count, 100)
    }

    func testAllAccountsCostsAndReaders() throws {
        let state = try server()
        func reading(_ key: String, _ name: String, _ at: Int?) -> LinkAccount {
            LinkAccount(key: AccountKey(rawValue: key), provider: "p", providerName: "P", name: name, fetchedAt: at)
        }
        state.report.accounts = [reading("a", "Own", 100), reading("b", "Never", nil)]
        var other = OtherMac()
        other.report.accounts = [reading("a", "Theirs", 200), reading("b", "Read", Int.min), reading("c", "Only", nil)]
        other.report.costs = ["p": [LinkCost(start: 600, dollars: 1), LinkCost(start: Int.max, dollars: .greatestFiniteMagnitude)]]
        other.askedAt = Int.max
        state.others[mini] = other
        state.report.costs = ["p": [LinkCost(start: 600, dollars: 1), LinkCost(start: Int.max, dollars: 1e308)]]
        let all = state.allAccounts()
        XCTAssertEqual(all.map(\.name), ["Own", "Never", "Only"])
        XCTAssertEqual(all.map(\.fetchedAt), [200, Int.min, nil])
        XCTAssertEqual(state.allCosts()["p"]?.map(\.start), [600, Int.max])
        XCTAssertEqual(state.allCosts()["p"]?.last?.dollars, .greatestFiniteMagnitude)
        XCTAssertEqual(state.readers(now: now), [mac, mini])
        state.others[mini]?.report.accounts = [reading("b", "Read", 5)]
        XCTAssertEqual(state.readers(now: now), [mac, mini], "this Mac has it but doesn't read it")
        state.others[mini]?.askedAt = Int.min
        XCTAssertEqual(state.readers(now: now), [mac])
    }

    func testAChangeThatCantBeAskedForIsRefused() throws {
        let state = try server()
        XCTAssertThrowsError(try state.seatsToChange(on: mini, now: now)) { XCTAssertEqual($0 as? Failure, .notFound) }
        state.others[mini] = OtherMac()
        XCTAssertThrowsError(try state.seatsToChange(on: mini, now: now)) { XCTAssertEqual($0 as? Failure, .offline) }
        state.others[mini]?.askedAt = now
        XCTAssertThrowsError(try state.seatsToChange(on: mini, now: now)) { XCTAssertEqual($0 as? Failure, .starting) }
        XCTAssertThrowsError(try state.seatsToChange(on: mac, now: now)) { XCTAssertEqual($0 as? Failure, .starting) }
    }
}
