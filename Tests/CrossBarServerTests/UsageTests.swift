import CrossBarMessages
import CrossBarUsage
import Foundation
import XCTest
@testable import CrossBarServer

private let book = "book"
private let mini = "mini"

final class UsageTests: XCTestCase {
    private func usage(_ days: String, _ allDays: String) throws -> StoredShared {
        try StoredShared(body: Data(#"{"days":\#(days),"all_days":\#(allDays)}"#.utf8))
    }

    /// The revision, and `[is_all, is_last, [[mac, day, parts]]]` of what another Mac gets.
    private func news(_ database: Database, _ mac: String, _ after: String) throws -> (revision: String, rest: NSObject) {
        let news = json(try database.news(.usage, for: mac, after: after).reply().body)
        let days = (news["days"] as? [NSObject] ?? []).map { [$0["mac"], $0["day"], $0["parts"]] }
        return (news["revision"].text, [news["is_all"], news["is_last"], days as NSArray] as NSArray)
    }

    private func stored(_ database: Database, _ mac: String) throws -> [String] {
        try database.connection.all("SELECT parts FROM usage WHERE mac = ?1 ORDER BY day", [mac]) { try $0.text(0) }
    }

    func testAMacLearnsOnlyWhatChangedOnTheOthers() throws {
        let database = try Database.inMemory()
        XCTAssertEqual(try news(database, book, "").rest, json("[true,true,[]]"))
        let first = try usage(#"[[1,[["a",0.1]]],[2,[["b",2]]]]"#, "[1,2]")
        try database.store(.usage, first, mac: mini)
        try database.store(.usage, usage(#"[[1,[["c"]]]]"#, "[1]"), mac: book)

        let (revision, all) = try news(database, book, "")
        XCTAssertEqual(all, json(#"[true,true,[["mini",1,[["a",0.1]]],["mini",2,[["b",2]]]]]"#))
        XCTAssertEqual(try database.revision(.usage, for: book), revision)
        XCTAssertEqual(try news(database, book, revision).rest, json("[false,true,[]]"))
        XCTAssertEqual(try news(database, mini, "").rest, json(#"[true,true,[["book",1,[["c"]]]]]"#))

        try database.store(.usage, first, mac: mini)
        XCTAssertEqual(try database.revision(.usage, for: book), revision, "nothing is new")
        try database.store(.usage, usage(#"[[3,[["d"]]]]"#, "[2,3]"), mac: mini)
        XCTAssertEqual(try news(database, book, revision).rest, json(#"[false,true,[["mini",3,[["d"]]],["mini",1,[]]]]"#))
    }

    func testANewDatabaseStartsFromNothing() throws {
        let old = try Database.inMemory()
        let new = try Database.inMemory()
        let one = try usage(#"[[1,[["a"]]]]"#, "[1]")
        try old.store(.usage, one, mac: mini)
        try new.store(.usage, one, mac: mini)
        let revision = try news(old, book, "").revision
        for unknown in [revision, "x.1", ".", "1"] {
            XCTAssertEqual(try news(new, book, unknown).rest, json(#"[true,true,[["mini",1,[["a"]]]]]"#), unknown)
        }
        try old.nameStore()
        XCTAssertEqual(try news(old, book, "").revision, revision, "it keeps its name")
    }

    func testAStrangeRevisionStartsFromNothing() throws {
        let database = try Database.inMemory()
        let store = try database.revision(.usage, for: book).dropLast(2)
        XCTAssertEqual(try news(database, book, "\(store).1").rest, json("[true,true,[]]"), "there is nothing yet")
        try database.store(.usage, usage(#"[[1,[["a"]]]]"#, "[1]"), mac: mini)
        for unknown in ["0", "-1", "2", "9223372036854775807", "9223372036854775808", "1.1", " 1", ""] {
            XCTAssertEqual(try news(database, book, "\(store).\(unknown)").rest[0], true as NSNumber, unknown)
        }
        XCTAssertEqual(try news(database, book, "\(store).1").rest, json("[false,true,[]]"))
    }

    func testMuchComesInPieces() throws {
        let database = try Database.inMemory()
        let long = String(repeating: "x", count: StoredSharedNews.longest / 2)
        let days = (1...5).map { #"[\#($0),["\#(long)"]]"# }.joined(separator: ",")
        try database.store(.usage, usage("[\(days)]", "[1,2,3,4,5]"), mac: mini)
        var revision = ""
        var got: [Int] = []
        for _ in 0..<5 {
            let news = try database.news(.usage, for: book, after: revision)
            XCTAssertEqual((news.shown() as LinkUsageNews).isAll, got.isEmpty)
            got += (news.shown() as LinkUsageNews).days.map(\.day)
            revision = news.revision
            if news.isLast { break }
            XCTAssertEqual(got.count % 2, 0)
        }
        XCTAssertEqual(got, [1, 2, 3, 4, 5])
    }

    func testAMacThatLeftCountsNoMore() throws {
        let database = try Database.inMemory()
        let one = try usage(#"[[1,[["a"]]]]"#, "[1]")
        for mac in [mini, book, "old"] { try database.store(.usage, one, mac: mac) }
        let revision = try news(database, book, "").revision
        try database.keep(.usage, of: [book, mini])
        XCTAssertEqual(try news(database, book, revision).rest, json(#"[false,true,[["old",1,[]]]]"#))
    }

    func testWhatIsKeptMeansWhatWasSent() throws {
        let database = try Database.inMemory()
        let parts = ##"[[0.1, 2, 1.50, 1e-8, 9223372036854775807, true, false, null], ["a\/b", "\u00e9\ud83d\ude00\n\u0001\"\\", {"k": [ ]}]]"##
        let body = Data(##"{"extra": {"a": [null]}, "all_days": [1], "days": [[1, \##(parts)]]}"##.utf8)
        try database.store(.usage, StoredShared(body: body), mac: mini)
        XCTAssertEqual(try stored(database, mini).map { json($0) }, [json(parts)])
        let revision = try database.revision(.usage, for: book)
        try database.store(.usage, StoredShared(body: body), mac: mini)
        XCTAssertEqual(try database.revision(.usage, for: book), revision, "the same day is written the same")
        let reply = try database.news(.usage, for: book, after: "").reply()
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(reply.headers["content-type"], "application/json; charset=utf-8")
        XCTAssertEqual(reply.headers["cache-control"], "no-store")
        XCTAssertEqual(json(reply.body)["days"][0]["parts"], json(parts))
    }

    func testAPartThatIsNotKnownIsPassedOnButNotShown() throws {
        let database = try Database.inMemory()
        let known = #"[900,"claude","model","claude:s",1,2,3,4,5,0.1,1,14]"#
        let longer = #"[900,"codex","other","",1,2,3,4,5,0.2,1,14,"more"]"#
        let unknown = #"[900,"newtool","model","",1,2,3,4,5,0.1,1,14]"#
        try database.store(.usage, usage("[[1,[\(known),\(unknown),\(longer)]]]", "[1]"), mac: mini)
        let news = try database.news(.usage, for: book, after: "")
        XCTAssertEqual((news.shown() as LinkUsageNews).days.map { $0.parts.map(\.model) }, [["model", "other"]])
        XCTAssertEqual((news.shown() as LinkUsageNews).days.first?.parts.first?.amount.cost, 0.1)
        XCTAssertEqual(json(try news.reply().body)["days"][0]["parts"], json("[\(known),\(unknown),\(longer)]"))
    }

    func testTheAppsOwnUsageIsKept() throws {
        let database = try Database.inMemory()
        var amount = UsagePart.Amount()
        amount.requests = 1
        amount.cost = 0.1
        let part = UsagePart(start: 900, harness: .opencode, model: "a/b", session: "opencode:s", amount: amount)
        var endless = part
        endless.amount.cost = .infinity
        try database.store(.usage, StoredShared(LinkUsage(days: [2: [part, endless]], allDays: [2])), mac: mini)
        XCTAssertEqual(try stored(database, mini), [#"[[900,"opencode","a/b","opencode:s",1,0,0,0,0,0.1,0,0]]"#])
        XCTAssertEqual((try database.news(.usage, for: book, after: "").shown() as LinkUsageNews).days, [LinkUsageNews.Day(mac: mini, day: 2, parts: [part])])
        try database.store(.usage, StoredShared(LinkUsage(days: [:], allDays: [])), mac: mini)
        XCTAssertEqual(try stored(database, mini), ["[]"])
    }

    func testStoredTextThatIsNoArrayIsNothing() throws {
        let database = try Database.inMemory()
        for (day, parts) in ["", "{}", "[1", "[1] x", String(repeating: "[", count: 100_000)].enumerated() {
            try database.write(.usage, mac: mini, day: day, parts: parts)
        }
        XCTAssertEqual(try news(database, book, "").rest[2], json(#"[["mini",0,[]],["mini",1,[]],["mini",2,[]],["mini",3,[]],["mini",4,[]]]"#))
    }

    func testABodyThatCanNotBeReadIsRefused() throws {
        let deep = String(repeating: "[", count: 100_000)
        for body in [
            "", "[]", "{}", #"{"days":[]}"#, #"{"all_days":[]}"#, #"{"days":[],"all_days":[]} x"#,
            #"{"days":[[1]],"all_days":[]}"#, #"{"days":[[1,[],2]],"all_days":[]}"#,
            #"{"days":[[1,{}]],"all_days":[]}"#, #"{"days":[],"all_days":["1"]}"#,
            #"{"days":[],"all_days":[9223372036854775808]}"#, #"{"days":[[1,[1e999]]],"all_days":[]}"#,
            #"{"days":[[1,[01]]],"all_days":[]}"#, #"{"days":[[1,["\ud800"]]],"all_days":[]}"#,
            "{\"days\":[[1,[\"\n\"]]],\"all_days\":[]}", #"{"days":[[1,[nul]]],"all_days":[]}"#, #"{"days":[[1,["a"#,
            #"{"days":[[1,\#(deep)"#
        ] {
            XCTAssertThrowsError(try StoredShared(body: Data(body.utf8)), String(body.prefix(80))) {
                XCTAssertEqual($0 as? Failure, .badRequest, String(body.prefix(80)))
            }
        }
        var bytes = Data(#"{"days":[[1,[""#.utf8)
        bytes.append(0xFF)
        bytes += Data(#""]]],"all_days":[]}"#.utf8)
        XCTAssertThrowsError(try StoredShared(body: bytes))
    }
}
