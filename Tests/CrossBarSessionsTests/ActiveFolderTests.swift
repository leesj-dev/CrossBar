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

    func test_signedInAccountStandsInForAMissingLog() {
        let other = "\(SessionsFixture.acctA)/second-org"
        XCTAssertEqual(ActiveFolder.protectedKeys(running: true, active: nil, signedInAccount: SessionsFixture.acctA,
                                                  folderKeys: keys + [other]),
                       [SessionsFixture.keyA, other])
    }

    func test_everyFolderIsProtectedWhenTheSignedInAccountHasNone() {
        XCTAssertEqual(ActiveFolder.protectedKeys(running: true, active: nil, signedInAccount: "unknown",
                                                  folderKeys: keys), Set(keys))
    }

    func test_bothAccountsAreProtectedWhenLogAndSettingsDisagree() {
        let account = String(SessionsFixture.keyB.prefix { $0 != "/" })
        XCTAssertEqual(ActiveFolder.protectedKeys(running: true, active: active, signedInAccount: account,
                                                  folderKeys: keys), Set(keys))
    }
}
