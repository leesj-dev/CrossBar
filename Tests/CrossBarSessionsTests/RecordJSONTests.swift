import XCTest
@testable import CrossBarSessions

final class RecordJSONTests: XCTestCase {
    private func str(_ d: Data) -> String { String(decoding: d, as: UTF8.self) }

    func test_changesOnlyTheTopLevelFlag() throws {
        let src = #"{"a":1,"meta":{"isArchived":false},"isArchived":false,"z":"x"}"#
        let out = try RecordJSON.withArchived(Data(src.utf8), true)
        XCTAssertEqual(str(out), #"{"a":1,"meta":{"isArchived":false},"isArchived":true,"z":"x"}"#)
    }

    func test_changesEveryScalarFlagIncludingEscapedKeys() throws {
        let src = #"{"isArchived":"old,}", "is\u0041rchived":null,"isArchived":false}"#
        let out = try RecordJSON.withArchived(Data(src.utf8), true)
        XCTAssertEqual(str(out), #"{"isArchived":true, "is\u0041rchived":true,"isArchived":true}"#)
    }

    func test_addsTheFlagWhenAbsent() throws {
        let out = try RecordJSON.withArchived(Data(#"{"b":2,"a":1}"#.utf8), true)
        XCTAssertEqual(str(out), #"{"b":2,"a":1,"isArchived":true}"#)
        let obj = try JSONSerialization.jsonObject(with: out) as? [String: Any]
        XCTAssertEqual(obj?["isArchived"] as? Bool, true)
        let empty = try RecordJSON.withArchived(Data("{ }".utf8), true)
        XCTAssertEqual(str(empty), #"{ "isArchived":true}"#)
    }

    func test_sameValueReturnsSameBytes() throws {
        let src = Data(#"{"isArchived":true, "a":1}"#.utf8)
        XCTAssertEqual(try RecordJSON.withArchived(src, true), src)
        let none = Data(#"{"a":1}"#.utf8)
        XCTAssertEqual(try RecordJSON.withArchived(none, false), none)
    }

    func test_flagInsideAStringIsIgnored() throws {
        let src = #"{"title":"\"isArchived\":false","isArchived" : false}"#
        let out = try RecordJSON.withArchived(Data(src.utf8), true)
        XCTAssertEqual(str(out), #"{"title":"\"isArchived\":false","isArchived" : true}"#)
        let only = #"{"title":"x \"isArchived\":true y"}"#
        let added = try RecordJSON.withArchived(Data(only.utf8), true)
        XCTAssertEqual(str(added), #"{"title":"x \"isArchived\":true y","isArchived":true}"#)
    }

    func test_throwsWhenNotAnObject() {
        XCTAssertThrowsError(try RecordJSON.withArchived(Data("[]".utf8), true))
        XCTAssertThrowsError(try RecordJSON.withArchived(Data("nope".utf8), true))
    }

    func test_refusesAnObjectOrArrayFlagInsteadOfDuplicatingTheKey() {
        for src in [#"{"a":1,"isArchived":{"x":1}}"#, #"{"isArchived":[true]}"#] {
            XCTAssertThrowsError(try RecordJSON.withArchived(Data(src.utf8), true)) {
                XCTAssertEqual($0 as? RecordJSON.UnsupportedFlag, RecordJSON.UnsupportedFlag())
            }
            XCTAssertThrowsError(try RecordJSON.withArchived(Data(src.utf8), false))
        }
    }
}
