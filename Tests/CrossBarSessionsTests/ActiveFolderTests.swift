import XCTest
@testable import CrossBarSessions

final class ActiveFolderTests: XCTestCase {
    private let active = ClaudeIdentity(account: SessionsFixture.acctA, org: SessionsFixture.orgA)
    private let keys = [SessionsFixture.keyA, SessionsFixture.keyB]

    func test_nothingProtectedWhenNotRunning() {
        XCTAssertEqual(ActiveFolder.protectedKeys(running: false, active: active, folderKeys: keys), [])
    }

    func test_activeFolderProtectedWhenRunning() {
        XCTAssertEqual(ActiveFolder.protectedKeys(running: true, active: active, folderKeys: keys), [SessionsFixture.keyA])
    }

    func test_everyFolderIsProtectedWhenActiveUnknown() {
        XCTAssertEqual(ActiveFolder.protectedKeys(running: true, active: nil, folderKeys: keys), Set(keys))
    }
}
