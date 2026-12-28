import CrossBarMessages
import Foundation
import XCTest
@testable import CrossBarServer

private let phone = LinkGuest.phone(canChange: true)
private let now = 1_798_340_400

final class PairingTests: XCTestCase {
    private func start(_ codes: inout PairingCodes) -> String {
        let code = codes.start(phone, now: now)
        XCTAssertEqual(code.expiresAt, now + 600)
        return code.text
    }

    func testACodeWorksOnce() {
        var codes = PairingCodes()
        let code = start(&codes)
        XCTAssertEqual(code.utf8.count, 9)
        XCTAssertEqual(Array(code.utf8)[4], UInt8(ascii: "-"))
        XCTAssertTrue(code.unicodeScalars.filter { $0 != "-" }.allSatisfy(PairingCodes.alphabet.contains))
        XCTAssertEqual(codes.check(code, isMac: false), .right(phone))
        XCTAssertEqual(codes.check(code, isMac: false), .noCode)
    }

    func testTheFifthWrongTryEndsACode() {
        var codes = PairingCodes()
        let code = start(&codes)
        for number in 1...4 { XCTAssertEqual(codes.check("wrong", isMac: false), .wrong(number)) }
        XCTAssertEqual(codes.check("", isMac: false), .locked)
        XCTAssertEqual(codes.check(code, isMac: false), .noCode)
    }

    func testANewCodeReplacesTheOldOneAndItsTries() {
        var codes = PairingCodes()
        let old = start(&codes)
        XCTAssertEqual(codes.check("wrong", isMac: false), .wrong(1))
        let new = start(&codes)
        XCTAssertEqual(codes.check(old, isMac: false), .wrong(1))
        XCTAssertEqual(codes.check(new, isMac: false), .right(phone))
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

    func testPhonesAreNamedAfterTheirBrowser() {
        let iphone = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_1 like Mac OS X) AppleWebKit/605.1.15"
        XCTAssertEqual(PairingCodes.deviceName(iphone), "iPhone")
        XCTAssertEqual(PairingCodes.deviceName("Mozilla/5.0 (iPad; CPU OS 26_1 like Mac OS X)"), "iPad")
        XCTAssertEqual(PairingCodes.deviceName("Mozilla/5.0 (Linux; Android 16; Pixel 10)"), "Android")
        XCTAssertEqual(PairingCodes.deviceName("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)"), "Mac")
        XCTAssertEqual(PairingCodes.deviceName("curl/8"), "Browser")
    }

    func testACodeConnectsOnlyWhatItWasMadeFor() {
        var codes = PairingCodes()
        var code = start(&codes)
        XCTAssertEqual(codes.check(code, isMac: true), .wrong(1))
        XCTAssertEqual(codes.check(code, isMac: false), .right(phone))
        code = codes.start(.mac, now: now).text
        XCTAssertEqual(codes.check(code, isMac: false), .wrong(1))
        XCTAssertEqual(codes.check(code, isMac: true), .right(.mac))
    }
}
