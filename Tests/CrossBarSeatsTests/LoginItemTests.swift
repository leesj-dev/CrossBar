import Foundation
import XCTest
@testable import CrossBarSeats

/// What `/usr/bin/security` is run with, recorded by a script in its place. See "Changing accounts" in docs/development.md.
final class LoginItemTests: XCTestCase {
    private var folder: URL!
    private var item: SecurityCommandItem!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("LoginItemTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tool = folder.appendingPathComponent("security")
        let script = "#!/bin/sh\nprintf '%s\\n' \"$@\" >\"$0.arguments\"\ncat >\"$0.input\"\n"
        try Data(script.utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        item = SecurityCommandItem(app: .claudeCode, service: "service", account: "account", tool: tool.path)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    func testAShortItemStaysOutOfTheArguments() throws {
        try item.write(Data("secret".utf8))

        XCTAssertEqual(try recorded("arguments"), "-i\n")
        XCTAssertTrue(try recorded("input").contains("-X \"736563726574\""))
    }

    func testAnItemTooLongForOneLineGoesInTheArguments() throws {
        try item.write(Data(String(repeating: "a", count: 3000).utf8))

        XCTAssertTrue(try recorded("arguments").hasSuffix("-X\n\(String(repeating: "61", count: 3000))\n"))
        XCTAssertEqual(try recorded("input"), "")
    }

    private func recorded(_ name: String) throws -> String {
        try String(contentsOf: folder.appendingPathComponent("security.\(name)"), encoding: .utf8)
    }
}
