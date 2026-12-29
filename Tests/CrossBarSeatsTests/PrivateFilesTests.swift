import CrossBarSystem
import XCTest
@testable import CrossBarSeats

final class PrivateFilesTests: XCTestCase {
    private var home: TestHome!

    override func setUp() { home = TestHome() }
    override func tearDown() { home.tearDown() }

    private func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! NSNumber).intValue
    }

    func test_flushFailurePreventsReplacement() throws {
        let url = home.url.appendingPathComponent("config")
        try write(Data([1]), to: url)
        XCTAssertThrowsError(try replaceAtomically(Data([2]), at: url, mode: 0, flushed: true))
        XCTAssertEqual(try Data(contentsOf: url), Data([1]))
    }

    func test_anAppLinkMustLeadToARegularFile() throws {
        let link = home.url.appendingPathComponent("link")
        let target = home.url.appendingPathComponent("target")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try replaceAppFile(Data([2]), at: link))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        XCTAssertThrowsError(try replaceAppFile(Data([2]), at: link))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path)
    }

    func test_writePrivateDoesNotFollowALink() throws {
        let link = home.url.appendingPathComponent("link")
        let target = home.url.appendingPathComponent("target")
        try write(Data([1]), to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        try writePrivate(Data([2]), to: link, flushed: true)
        XCTAssertEqual(try Data(contentsOf: target), Data([1]))
        XCTAssertEqual(try Data(contentsOf: link), Data([2]))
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
