import XCTest
@testable import CrossBarSeats

/// Runs against a shell script that stands in for `/usr/bin/security`, so no test touches a Keychain.
final class SecurityCommandItemTests: XCTestCase {
    private var folder: URL!
    private var item: SecurityCommandItem!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("SecurityCommandItemTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        item = SecurityCommandItem(app: .claudeCode, service: "test-service", account: "test-account")
        item.tool = try script("""
        here=$(dirname "$0")
        printf '%s\\n' "$@" > "$here/arguments"
        [ "$1" = "-i" ] && cat > "$here/input"
        [ -f "$here/output" ] && cat "$here/output"
        [ -f "$here/status" ] && exit "$(cat "$here/status")"
        exit 0
        """)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func script(_ body: String) throws -> String {
        let url = folder.appendingPathComponent("security-\(UUID().uuidString)")
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url.path
    }

    private func answer(_ output: String = "", status: Int32 = 0) throws {
        try Data(output.utf8).write(to: folder.appendingPathComponent("output"))
        try Data("\(status)".utf8).write(to: folder.appendingPathComponent("status"))
    }

    private func recorded(_ name: String) -> String? {
        try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
    }

    private func message(_ body: () throws -> Void) -> String? {
        do {
            try body()
            return nil
        } catch {
            return (error as? SeatError)?.message
        }
    }

    func testReadsValueWithoutItsFinalNewline() throws {
        try answer("{\"a\":1}\n")
        XCTAssertEqual(try item.read(), Data("{\"a\":1}".utf8))
        XCTAssertEqual(recorded("arguments"), "find-generic-password\n-a\ntest-account\n-w\n-s\ntest-service\n")
    }

    func testDecodesValuePrintedAsHex() throws {
        try answer("7b2261223a2262c3a9227d\n")
        XCTAssertEqual(try item.read(), Data("{\"a\":\"bé\"}".utf8))
    }

    func testMissingItemIsNotAnError() throws {
        try answer(status: SecurityCommandItem.itemNotFound)
        XCTAssertNil(try item.read())
        XCTAssertNil(try item.modifiedAt())
        XCTAssertFalse(try item.serviceHasItem())
        XCTAssertNoThrow(try item.delete())
    }

    func testOtherFailuresAreErrors() throws {
        try answer(status: 36)
        XCTAssertEqual(
            message { _ = try item.read() }, "The Keychain refused to read Claude CLI's sign-in (error 36).")
        XCTAssertThrowsError(try item.modifiedAt())
        XCTAssertThrowsError(try item.serviceHasItem())
        XCTAssertEqual(
            message { try item.write(Data("x".utf8)) }, "The Keychain refused to save Claude CLI's sign-in (error 36).")
        XCTAssertEqual(
            message { try item.delete() }, "The Keychain refused to clear Claude CLI's sign-in (error 36).")
    }

    func testShortValueGoesThroughStandardInput() throws {
        try item.write(Data("hi".utf8))
        XCTAssertEqual(recorded("arguments"), "-i\n")
        XCTAssertEqual(recorded("input"), "add-generic-password -U -a \"test-account\" -s \"test-service\" -X \"6869\"\n")
    }

    func testLongValueGoesInArguments() throws {
        let value = Data(repeating: UInt8(ascii: "a"), count: SecurityCommandItem.interactiveLineLimit / 2)
        try item.write(value)
        let hex = String(repeating: "61", count: value.count)
        XCTAssertEqual(recorded("arguments"), "add-generic-password\n-U\n-a\ntest-account\n-s\ntest-service\n-X\n\(hex)\n")
        XCTAssertNil(recorded("input"))
    }

    func testReadsModificationDate() throws {
        try answer("attributes:\n    \"mdat\"<timedate>=0x32  \"20261222032135Z\\000\"\n")
        XCTAssertEqual(try item.modifiedAt(), ISO8601DateFormatter().date(from: "2026-12-22T03:21:35Z"))
        XCTAssertTrue(try item.serviceHasItem())
    }

    /// Stands for a Keychain that never answers. The script leaves its process number behind.
    private func stall(ignoringTermination: Bool) throws {
        item.tool = try script("""
        \(ignoringTermination ? "trap '' TERM" : "")
        echo $$ > "$(dirname "$0")/pid"
        sleep 5
        """)
        item.limit = .seconds(1)
    }

    private func assertToolEnded(file: StaticString = #filePath, line: UInt = #line) throws {
        let pid = try XCTUnwrap(recorded("pid").flatMap { Int32($0.trimmingCharacters(in: .newlines)) }, file: file, line: line)
        XCTAssertEqual(kill(pid, 0), -1, file: file, line: line)
    }

    func testToolThatDoesNotAnswerIsEnded() throws {
        try stall(ignoringTermination: false)
        XCTAssertEqual(
            message { _ = try item.read() }, "The Keychain took too long to read Claude CLI's sign-in.")
        try assertToolEnded()
    }

    func testToolThatIgnoresTerminationIsKilled() throws {
        try stall(ignoringTermination: true)
        let started = ContinuousClock.now
        XCTAssertEqual(
            message { try item.write(Data("x".utf8)) },
            "The Keychain took too long to save Claude CLI's sign-in.")
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(4))
        try assertToolEnded()
    }

    func testWritingLeavesSignalHandlingAlone() throws {
        let before = signal(SIGPIPE, SIG_DFL)
        defer { signal(SIGPIPE, before) }
        try item.write(Data("x".utf8))
        let after = signal(SIGPIPE, SIG_DFL)
        XCTAssertEqual(unsafeBitCast(after, to: Int.self), unsafeBitCast(SIG_DFL, to: Int.self))
    }
}
