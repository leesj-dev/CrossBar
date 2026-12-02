import XCTest
@testable import CrossBarSessions

final class PrivateFilesTests: XCTestCase {
    private var home: TestHome!

    override func setUp() { home = TestHome() }
    override func tearDown() { home.tearDown() }

    private func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! NSNumber).intValue
    }

    func test_writePrivateMakesPrivateFileAndFolder() throws {
        let folder = home.url.appendingPathComponent("a/b", isDirectory: true)
        let file = folder.appendingPathComponent("x.json")
        try writePrivate(Data("one".utf8), to: file)
        XCTAssertEqual(try mode(file), 0o600)
        XCTAssertEqual(try mode(folder), 0o700)
        XCTAssertEqual(try Data(contentsOf: file), Data("one".utf8))
        try writePrivate(Data("two".utf8), to: file)
        XCTAssertEqual(try Data(contentsOf: file), Data("two".utf8))
        XCTAssertEqual(try mode(file), 0o600)
    }

    func test_replaceAtomicallyAppliesModeAndLeavesNoTemporaryFile() throws {
        let file = home.url.appendingPathComponent("config.json")
        try replaceAtomically(Data("v1".utf8), at: file, mode: 0o644)
        try replaceAtomically(Data("v2".utf8), at: file, mode: 0o644)
        XCTAssertEqual(try Data(contentsOf: file), Data("v2".utf8))
        XCTAssertEqual(try mode(file), 0o644)
        let names = try FileManager.default.contentsOfDirectory(atPath: home.url.path)
        XCTAssertEqual(names, ["config.json"])
    }

    func test_replaceAtomicallyCleansUpWhenRenameFails() throws {
        // A non-empty directory at the destination makes rename fail after the temp file was written.
        let target = home.url.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target.appendingPathComponent("inner"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try replaceAtomically(Data("x".utf8), at: target, mode: 0o600))
        let names = try FileManager.default.contentsOfDirectory(atPath: home.url.path)
        XCTAssertEqual(names, ["target"])
    }
}
