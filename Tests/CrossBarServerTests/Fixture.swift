import Foundation
import XCTest

/// The page also reads these answers in web/src/server-answers.test.ts.
/// To update them after an intentional API change, run
/// UPDATE_FIXTURES=1 script/test_quiet.sh --filter PhoneAnswerFilesTests
/// and review the diff in Tests/Fixtures/web.
enum Fixture {
    static func assertSame(_ value: NSObject, _ path: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/\(path)")
        if ProcessInfo.processInfo.environment["UPDATE_FIXTURES"] == "1" {
            try Data((text(value) + "\n").utf8).write(to: url, options: .atomic)
        }
        XCTAssertEqual(try text(value), try text(json(Data(contentsOf: url))), "not as in Tests/Fixtures/\(path)", file: file, line: line)
    }

    /// Compared as text, because true and 1 are equal as `NSNumber`.
    private static func text(_ value: NSObject) throws -> String {
        let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try JSONSerialization.data(withJSONObject: value, options: options), as: UTF8.self)
    }
}
