import CrossBarMessages
import Foundation
import XCTest
@testable import CrossBarServer

private let id = TestServer.id

private func sent() -> Requests {
    let wish = LinkWish(mac: "m", app: .codex, account: AccountKey(rawValue: "codex:a"), confirmedSessions: 2)
    var requests = Requests(log: { _ in })
    _ = requests.add(id, wish, by: nil, now: 0)
    return requests
}

private func state(_ requests: inout Requests, _ now: Int) -> LinkChange.State? {
    requests.settle(now: now)
    return requests.change(id)?.state
}

private func refreshing(_ macs: [String]) -> Requests {
    var requests = Requests(log: { _ in })
    requests.refresh = Refresh(id: id, macs: macs, now: 0)
    return requests
}

final class RequestsTests: XCTestCase {
    func testAChangeNobodyStartsExpires() throws {
        var requests = sent()
        XCTAssertEqual(state(&requests, 31), .waiting)
        XCTAssertTrue(requests.isChanging(mac: "m", app: .codex) && !requests.isChanging(mac: "m", app: .claudeApp))
        XCTAssertEqual(state(&requests, 32), .expired)
        XCTAssertFalse(requests.isChanging(mac: "m", app: .codex))
        XCTAssertEqual(
            json(try XCTUnwrap(requests.change(id))),
            json(#"""
                {"id":"\#(id)","mac":"m","app":"codex","account_id":"codex:a","state":"expired",
                 "message":"CrossBar didn't answer, so nothing was changed."}
                """#))
        XCTAssertEqual(state(&requests, 631), .expired)
        XCTAssertNil(state(&requests, 632))
    }

    func testAChangeWithoutAResultEndsUnknown() {
        var requests = sent()
        requests.started(id, mac: "m", now: 20)
        XCTAssertEqual(state(&requests, 199), .running)
        XCTAssertEqual(state(&requests, 200), .unknown)
        requests.started(id, mac: "m", now: 201)
        XCTAssertEqual(state(&requests, 201), .unknown)
        requests.ended(id, .done, mac: "m", now: 300)
        XCTAssertEqual(state(&requests, 899), .done)
        XCTAssertNil(requests.change(id)?.shown.message)
        XCTAssertNil(state(&requests, 900))
    }

    func testALateStartOrResultWins() {
        var requests = sent()
        requests.settle(now: 40)
        requests.started(id, mac: "m", now: 41)
        XCTAssertEqual(state(&requests, 41), .running)
        XCTAssertNil(requests.change(id)?.shown.message)

        requests = sent()
        requests.settle(now: 40)
        requests.ended(id, .failed("No."), mac: "m", now: 41)
        XCTAssertEqual(state(&requests, 41), .failed)
        XCTAssertEqual(requests.change(id)?.shown.message, "No.")
        requests.ended(id, .done, mac: "m", now: 42)
        XCTAssertEqual(state(&requests, 42), .failed, "only the first result counts")
    }

    func testAQuestionComesWithItsTexts() throws {
        var requests = sent()
        requests.started(id, mac: "m", now: 1)
        requests.ended(id, .needsConfirmation(sessions: 2, title: "T", message: "M", confirm: "C"), mac: "m", now: 2)
        XCTAssertEqual(
            json(try XCTUnwrap(requests.change(id))),
            json(#"""
                {"id":"\#(id)","mac":"m","app":"codex","account_id":"codex:a",
                 "state":"needs_confirmation","sessions":2,"title":"T","message":"M","confirm":"C"}
                """#))
    }

    func testARefreshEndsWithItsResultOrAfterAWhile() throws {
        var requests = refreshing(["m"])
        func running(_ now: Int) -> Bool { requests.refresh?.isRunning(now: now) == true }
        XCTAssertTrue(running(31) && !running(32), "nobody started it")
        requests.started(id, mac: "m", now: 5)
        XCTAssertTrue(running(149) && !running(150))
        requests.ended(id, .done, mac: "m", now: 10)
        XCTAssertFalse(running(10))
        let refresh = try XCTUnwrap(requests.refresh)
        XCTAssertTrue(refresh.isRecent(now: 29) && !refresh.isRecent(now: 30))
    }

    func testAnotherMacStartsOnlyItsOwnRequestsOnceAndInTime() throws {
        var requests = sent()
        XCTAssertEqual(requests.waiting(for: "m", now: 31).count, 1)
        XCTAssertTrue(requests.waiting(for: "other", now: 0).isEmpty)
        XCTAssertFalse(requests.approve(id, mac: "other", now: 1))
        XCTAssertTrue(requests.approve(id, mac: "m", now: 1))
        XCTAssertFalse(requests.approve(id, mac: "m", now: 1), "once")
        XCTAssertTrue(requests.waiting(for: "m", now: 1).isEmpty)
        requests.ended(id, .done, mac: "other", now: 2)
        XCTAssertEqual(state(&requests, 2), .running)
        requests.ended(id, .done, mac: "m", now: 2)
        XCTAssertEqual(state(&requests, 2), .done)

        requests = sent()
        requests.settle(now: 32)
        XCTAssertFalse(requests.approve(id, mac: "m", now: 32), "too late")

        requests = refreshing(["m", "n"])
        XCTAssertTrue(requests.approve(id, mac: "m", now: 1) && !requests.approve(id, mac: "m", now: 1))
        XCTAssertTrue(!requests.approve(id, mac: "n", now: 32) && !requests.approve(id, mac: "o", now: 1))
        requests.ended(id, .done, mac: "m", now: 5)
        let refresh = try XCTUnwrap(requests.refresh)
        XCTAssertTrue(refresh.isRunning(now: 31) && !refresh.isRunning(now: 32))
    }

    func testWaitingAndRefusedChanges() {
        var requests = sent()
        XCTAssertEqual(
            requests.waiting(for: "m", now: 1),
            [LinkWaiting(id: id, kind: .change(.codex, to: AccountKey(rawValue: "codex:a"), confirmedSessions: 2))])
        let wish = LinkWish(mac: "n", app: .codex, account: AccountKey(rawValue: "codex:a"))
        requests.refuse("b", wish, by: "x", reason: "No.", now: 1)
        requests.refuse("a", wish, by: "x", reason: "No.", now: 1)
        XCTAssertEqual(requests.asked(by: "x").map(\.id), ["a", "b"])
        XCTAssertEqual(requests.change("a")?.shown, LinkChange(id: "a", state: .failed, message: "No."))
    }
}
