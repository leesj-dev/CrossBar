import XCTest
@testable import CrossBarKit

final class OtherUsersTests: XCTestCase {
    func testOnlyPeopleCount() {
        func exist(_ name: String, _ id: uid_t, _ shell: String = "/bin/zsh") -> Bool {
            OtherUsers.exist(in: [.init(name: "me", id: 501, shell: "/bin/zsh"), .init(name: name, id: id, shell: shell)], own: 501)
        }
        XCTAssertTrue(exist("friend", 502))
        XCTAssertFalse(exist("root", 0))
        XCTAssertFalse(exist("daemon", 1))
        XCTAssertFalse(exist("_helper", 502))
        XCTAssertFalse(exist("service", 502, "/usr/bin/false"))
        XCTAssertFalse(exist("service", 502, "/usr/sbin/nologin"))
        XCTAssertFalse(exist("nobody", .max - 1))
        XCTAssertFalse(OtherUsers.exist(in: [.init(name: "me", id: 501, shell: "/bin/zsh")], own: 501))
    }
}
