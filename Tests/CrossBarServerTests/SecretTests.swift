import CrossBarSystem
import Foundation
import XCTest
@testable import CrossBarServer

final class SecretTests: XCTestCase {
    func testIdsAndTokens() {
        let id = Secret.uuid()
        XCTAssertTrue(Secret.isUUID(id) && Array(id.utf8)[14] == UInt8(ascii: "4"), id)
        XCTAssertNotEqual(id, Secret.uuid())
        XCTAssertEqual(Secret.token().utf8.count, 64)
        XCTAssertTrue(Secret.isUUID("4a1d1f0e-7f8b-4b53-9a43-1c9a4c0e2b01"))
        for bad in ["", "4A1D1F0E-7F8B-4B53-9A43-1C9A4C0E2B01", "4a1d1f0e7f8b-4b53-9a43-1c9a4c0e2b01-"] {
            XCTAssertFalse(Secret.isUUID(bad), bad)
        }
    }

    func testHashesAsHex() {
        let hash = Secret.hash("abc")
        XCTAssertEqual(hex(hash), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(Secret.unhex(hex(hash)), hash)
        for bad in ["", "ab", String(repeating: "g", count: 64), String(repeating: "é", count: 32)] {
            XCTAssertNil(Secret.unhex(bad), bad)
        }
    }
}
