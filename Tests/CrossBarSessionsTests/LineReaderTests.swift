import Foundation
import libzstd
import XCTest
@testable import CrossBarSessions

final class LineReaderTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("crossbar-linereader-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func lines(in url: URL) throws -> [String] {
        var out: [String] = []
        try LineReader.forEachLine(in: url) { out.append(String(decoding: $0, as: UTF8.self)) }
        return out
    }

    private func zstd(_ data: Data) -> Data {
        let bound = ZSTD_compressBound(data.count)
        var out = Data(count: bound)
        let written = out.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                ZSTD_compress(dst.baseAddress, bound, src.baseAddress, data.count, 3)
            }
        }
        return out.prefix(written)
    }

    func test_readsLinesWithoutTrailingNewlineAndCRLF() throws {
        let url = dir.appendingPathComponent("a.jsonl")
        try Data("a\r\nb\nc".utf8).write(to: url)
        XCTAssertEqual(try lines(in: url), ["a", "b", "c"])
    }

    func test_trailingNewlineDeliversNoEmptyFinalLine() throws {
        let url = dir.appendingPathComponent("b.jsonl")
        try Data("a\n\nb\n".utf8).write(to: url)
        XCTAssertEqual(try lines(in: url), ["a", "", "b"])
    }

    func test_linesSpanningChunkBoundaries() throws {
        let url = dir.appendingPathComponent("c.jsonl")
        let long = String(repeating: "y", count: 200_000)
        try Data("\(long)\nshort\n\(long)".utf8).write(to: url)
        XCTAssertEqual(try lines(in: url), [long, "short", long])
    }

    func test_readsZstdFileIdenticallyToPlainFile() throws {
        let fixture = Bundle.module.url(forResource: "claude", withExtension: "jsonl", subdirectory: "Fixtures")!
        let raw = try Data(contentsOf: fixture)
        let plain = dir.appendingPathComponent("claude.jsonl")
        let packed = dir.appendingPathComponent("claude.jsonl.zst")
        try raw.write(to: plain)
        try zstd(raw).write(to: packed)
        let expected = try lines(in: plain)
        XCTAssertEqual(expected.count, 7)
        XCTAssertEqual(try lines(in: packed), expected)
    }

    func test_readsLargeZstdFileAcrossManyChunks() throws {
        var text = ""
        for i in 0..<20_000 { text += "line-\(i)-" + String(repeating: "z", count: 40) + "\n" }
        let url = dir.appendingPathComponent("big.jsonl.zst")
        try zstd(Data(text.utf8)).write(to: url)
        let result = try lines(in: url)
        XCTAssertEqual(result.count, 20_000)
        XCTAssertEqual(result.last, "line-19999-" + String(repeating: "z", count: 40))
    }

    func test_corruptZstdThrows() throws {
        let url = dir.appendingPathComponent("bad.jsonl.zst")
        try Data((0..<256).map { UInt8(($0 &* 37 &+ 11) & 0xFF) }).write(to: url)
        XCTAssertThrowsError(try LineReader.forEachLine(in: url) { _ in })
    }

    func test_truncatedZstdThrows() throws {
        let url = dir.appendingPathComponent("cut.jsonl.zst")
        let packed = zstd(Data(String(repeating: "abcdefgh\n", count: 5000).utf8))
        try packed.prefix(packed.count / 2).write(to: url)
        XCTAssertThrowsError(try LineReader.forEachLine(in: url) { _ in })
    }
}
