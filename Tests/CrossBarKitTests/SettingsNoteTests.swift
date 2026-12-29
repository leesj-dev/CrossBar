import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class SettingsNoteTests: XCTestCase {
    func testDeviceNameRemainsLiteral() {
        let name = "**Mac** [desk](folder)"
        XCTAssertEqual(SettingsNote(name).text, name)
    }
}
