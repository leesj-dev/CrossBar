import CrossBarMessages
import Foundation
import XCTest
@testable import CrossBarServer

private let now = 1_798_340_400

final class PairingTests: XCTestCase {
    private func start(_ codes: inout PairingCodes) -> String {
        let code = codes.start(now: now)
        XCTAssertEqual(code.expiresAt, now + 600)
        return code.text
    }

    func testACodeWorksOnce() {
        var codes = PairingCodes()
        let code = start(&codes)
        XCTAssertEqual(code.utf8.count, 9)
        XCTAssertEqual(Array(code.utf8)[4], UInt8(ascii: "-"))
        XCTAssertTrue(code.unicodeScalars.filter { $0 != "-" }.allSatisfy(PairingCodes.alphabet.contains))
        XCTAssertEqual(codes.check(code), .right)
        XCTAssertEqual(codes.check(code), .noCode)
    }

    func testTheFifthWrongTryEndsACode() {
        var codes = PairingCodes()
        let code = start(&codes)
        for number in 1...4 { XCTAssertEqual(codes.check("wrong"), .wrong(number)) }
        XCTAssertEqual(codes.check(""), .locked)
        XCTAssertEqual(codes.check(code), .noCode)
    }

    func testANewCodeReplacesTheOldOneAndItsTries() {
        var codes = PairingCodes()
        let old = start(&codes)
        XCTAssertEqual(codes.check("wrong"), .wrong(1))
        let new = start(&codes)
        XCTAssertEqual(codes.check(old), .wrong(1))
        XCTAssertEqual(codes.check(new), .right)
    }

    func testCodesExpireAndCanBeCancelled() {
        var codes = PairingCodes()
        XCTAssertFalse(codes.cancel())
        _ = start(&codes)
        XCTAssertFalse(codes.expire(now: now + 599))
        XCTAssertTrue(codes.expire(now: now + 600))
        XCTAssertFalse(codes.isActive)
        _ = start(&codes)
        XCTAssertTrue(codes.cancel())
        XCTAssertFalse(codes.isActive)
    }

    func testTypingIsForgiving() {
        XCTAssertEqual(PairingCodes.normalized(" 7k3m–q9td\n"), "7K3MQ9TD")
        XCTAssertEqual(PairingCodes.normalized("oOiIlL-uU"), "001111")
        XCTAssertEqual(PairingCodes.normalized("ｋ한"), "")
    }
}
