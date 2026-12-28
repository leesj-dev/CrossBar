import CrossBarMessages
import CrossBarUsage
import Foundation
import XCTest
@testable import CrossBarServer

private let book = "book"
private let mini = "mini"

final class UsageTests: XCTestCase {
    private func usage(_ days: String, _ allDays: String) throws -> StoredUsage {
        try StoredUsage(body: Data(#"{"days":\#(days),"all_days":\#(allDays)}"#.utf8))
    }

    /// The revision, and `[is_all, is_last, [[mac, day, parts]]]` of what another Mac gets.
    private func news(_ database: Database, _ mac: String, _ after: String) throws -> (revision: String, rest: NSObject) {
        let news = json(try database.usageNews(for: mac, after: after).reply().body)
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
        try database.storeUsage(first, mac: mini)
        try database.storeUsage(usage(#"[[1,[["c"]]]]"#, "[1]"), mac: book)

        let (revision, all) = try news(database, book, "")
        XCTAssertEqual(all, json(#"[true,true,[["mini",1,[["a",0.1]]],["mini",2,[["b",2]]]]]"#))
        XCTAssertEqual(try database.usageRevision(for: book), revision)
        XCTAssertEqual(try news(database, book, revision).rest, json("[false,true,[]]"))
        XCTAssertEqual(try news(database, mini, "").rest, json(#"[true,true,[["book",1,[["c"]]]]]"#))

        try database.storeUsage(first, mac: mini)
        XCTAssertEqual(try database.usageRevision(for: book), revision, "nothing is new")
        try database.storeUsage(usage(#"[[3,[["d"]]]]"#, "[2,3]"), mac: mini)
        XCTAssertEqual(try news(database, book, revision).rest, json(#"[false,true,[["mini",3,[["d"]]],["mini",1,[]]]]"#))
    }

    func testANewDatabaseStartsFromNothing() throws {
        let old = try Database.inMemory()
        let new = try Database.inMemory()
        let one = try usage(#"[[1,[["a"]]]]"#, "[1]")
        try old.storeUsage(one, mac: mini)
        try new.storeUsage(one, mac: mini)
        let revision = try news(old, book, "").revision
        for unknown in [revision, "x.1", ".", "1"] {
            XCTAssertEqual(try news(new, book, unknown).rest, json(#"[true,true,[["mini",1,[["a"]]]]]"#), unknown)
        }
        try old.nameStore()
        XCTAssertEqual(try news(old, book, "").revision, revision, "it keeps its name")
    }

    func testAStrangeRevisionStartsFromNothing() throws {
        let database = try Database.inMemory()
        let store = try database.usageRevision(for: book).dropLast(2)
        XCTAssertEqual(try news(database, book, "\(store).1").rest, json("[true,true,[]]"), "there is nothing yet")
        try database.storeUsage(usage(#"[[1,[["a"]]]]"#, "[1]"), mac: mini)
        for unknown in ["0", "-1", "2", "9223372036854775807", "9223372036854775808", "1.1", " 1", ""] {
            XCTAssertEqual(try news(database, book, "\(store).\(unknown)").rest[0], true as NSNumber, unknown)
        }
        XCTAssertEqual(try news(database, book, "\(store).1").rest, json("[false,true,[]]"))
    }

    func testMuchComesInPieces() throws {
        let database = try Database.inMemory()
        let long = String(repeating: "x", count: StoredUsageNews.longest / 2)
        let days = (1...5).map { #"[\#($0),["\#(long)"]]"# }.joined(separator: ",")
        try database.storeUsage(usage("[\(days)]", "[1,2,3,4,5]"), mac: mini)
        var revision = ""
        var got: [Int] = []
        for _ in 0..<5 {
            let news = try database.usageNews(for: book, after: revision)
            XCTAssertEqual(news.shown.isAll, got.isEmpty)
            got += news.shown.days.map(\.day)
            revision = news.revision
            if news.isLast { break }
            XCTAssertEqual(got.count % 2, 0)
        }
        XCTAssertEqual(got, [1, 2, 3, 4, 5])
    }

    func testAMacThatLeftCountsNoMore() throws {
        let database = try Database.inMemory()
        let one = try usage(#"[[1,[["a"]]]]"#, "[1]")
        for mac in [mini, book, "old"] { try database.storeUsage(one, mac: mac) }
        let revision = try news(database, book, "").revision
        try database.keepUsage(of: [book, mini])
        XCTAssertEqual(try news(database, book, revision).rest, json(#"[false,true,[["old",1,[]]]]"#))
    }

    func testWhatIsKeptMeansWhatWasSent() throws {
        let database = try Database.inMemory()
        let parts = ##"[[0.1, 2, 1.50, 1e-8, 9223372036854775807, true, false, null], ["a\/b", "\u00e9\ud83d\ude00\n\u0001\"\\", {"k": [ ]}]]"##
        let body = Data(##"{"extra": {"a": [null]}, "all_days": [1], "days": [[1, \##(parts)]]}"##.utf8)
        try database.storeUsage(StoredUsage(body: body), mac: mini)
        XCTAssertEqual(try stored(database, mini).map { json($0) }, [json(parts)])
        let revision = try database.usageRevision(for: book)
        try database.storeUsage(StoredUsage(body: body), mac: mini)
        XCTAssertEqual(try database.usageRevision(for: book), revision, "the same day is written the same")
        let reply = try database.usageNews(for: book, after: "").reply()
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
        try database.storeUsage(usage("[[1,[\(known),\(unknown),\(longer)]]]", "[1]"), mac: mini)
        let news = try database.usageNews(for: book, after: "")
        XCTAssertEqual(news.shown.days.map { $0.parts.map(\.model) }, [["model", "other"]])
        XCTAssertEqual(news.shown.days.first?.parts.first?.amount.cost, 0.1)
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
        try database.storeUsage(StoredUsage(LinkUsage(days: [2: [part, endless]], allDays: [2])), mac: mini)
        XCTAssertEqual(try stored(database, mini), [#"[[900,"opencode","a/b","opencode:s",1,0,0,0,0,0.1,0,0]]"#])
        XCTAssertEqual(try database.usageNews(for: book, after: "").shown.days, [LinkUsageNews.Day(mac: mini, day: 2, parts: [part])])
        try database.storeUsage(StoredUsage(LinkUsage(days: [:], allDays: [])), mac: mini)
        XCTAssertEqual(try stored(database, mini), ["[]"])
    }

    func testStoredTextThatIsNoArrayIsNothing() throws {
        let database = try Database.inMemory()
        for (day, parts) in ["", "{}", "[1", "[1] x", String(repeating: "[", count: 100_000)].enumerated() {
            try database.writeUsage(mac: mini, day: day, parts: parts)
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
            #"{"days":[[1,\#(deep)"#,
        ] {
            XCTAssertThrowsError(try StoredUsage(body: Data(body.utf8)), String(body.prefix(80))) {
                XCTAssertEqual($0 as? Failure, .badRequest, String(body.prefix(80)))
            }
        }
        var bytes = Data(#"{"days":[[1,[""#.utf8)
        bytes.append(0xFF)
        bytes += Data(#""]]],"all_days":[]}"#.utf8)
        XCTAssertThrowsError(try StoredUsage(body: bytes))
    }
}
