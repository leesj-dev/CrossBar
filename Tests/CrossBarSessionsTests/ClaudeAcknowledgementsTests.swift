import XCTest
@testable import CrossBarSessions

/// Writes the LevelDB write-ahead log format; checksums are left zero, as the reader does not check them.
enum LevelDBFixture {
    static func log(_ entries: [(key: [UInt8], value: [UInt8]?)], sequence: UInt8 = 1) -> Data {
        var batch: [UInt8] = [sequence, 0, 0, 0, 0, 0, 0, 0, UInt8(entries.count), 0, 0, 0]
        func put(_ bytes: [UInt8]) {
            var n = bytes.count
            while n >= 0x80 { batch.append(UInt8(n & 0x7f) | 0x80); n >>= 7 }
            batch.append(UInt8(n))
            batch += bytes
        }
        for entry in entries {
            batch.append(entry.value == nil ? 0 : 1)
            put(entry.key)
            if let value = entry.value { put(value) }
        }
        return Data([0, 0, 0, 0, UInt8(batch.count & 0xff), UInt8(batch.count >> 8), 1] + batch)
    }
}

final class ClaudeAcknowledgementsTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("crossbar-ldb-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private func write(_ name: String, _ data: Data) throws { try data.write(to: directory.appendingPathComponent(name)) }

    private func stored(_ json: String) -> [UInt8] { [1] + Array(json.utf8) }

    func test_theNewestVersionWinsAndADeletionEmpties() throws {
        let key = ClaudeAcknowledgements.key
        try write("000002.log", LevelDBFixture.log([(key, stored(#"{"state":{"ackedAt":{"local_a":2}}}"#))], sequence: 9))
        try write("000001.log", LevelDBFixture.log([(key, stored(#"{"state":{"ackedAt":{"local_a":1}}}"#))], sequence: 3))
        XCTAssertEqual(ClaudeAcknowledgements.read(directory), ["local_a": 2])
        try write("000003.log", LevelDBFixture.log([(key, nil)], sequence: 20))
        XCTAssertEqual(ClaudeAcknowledgements.read(directory), [:])
    }

    func test_damagedFilesAreSkipped() throws {
        try write("000001.log", Data([1, 2, 3, 4, 0xff, 0xff, 1, 0]))
        try write("000002.ldb", Data(repeating: 0xff, count: 200))
        XCTAssertEqual(ClaudeAcknowledgements.read(directory), [:])
    }

    func test_snappyCopiesAreExpanded() throws {
        // Length 12: the literal "abc", then 9 bytes copied from 3 back, overlapping itself.
        XCTAssertEqual(try LevelDBReader.unsnappy([12, 0x08, 0x61, 0x62, 0x63, 0x15, 0x03]), Array("abcabcabcabc".utf8))
        XCTAssertThrowsError(try LevelDBReader.unsnappy([4, 0x15, 0x03]))
    }

    func test_acknowledgingEditsOnlyWhatSaysTheSessionWaits() throws {
        let record = #"{"sessionId":"s","postTurnSummary":{"status_category":"blocked","status_detail":"a } \\\" , b"},"standingAsk":{"at":5,"text":"q"},"title":"t"}"#
        XCTAssertEqual(String(decoding: try RecordJSON.acknowledged(Data(record.utf8)), as: UTF8.self),
                       #"{"sessionId":"s","postTurnSummary":{"status_category":"completed","status_detail":"a } \\\" , b"},"title":"t"}"#)
        let last = #"{"a":[1,{"b":2}], "standingAsk":{"at":5}}"#
        XCTAssertEqual(String(decoding: try RecordJSON.acknowledged(Data(last.utf8)), as: UTF8.self), #"{"a":[1,{"b":2}]}"#)
        let done = #"{"postTurnSummary":{"status_category":"review_ready"},"postTurnSummaryFor":"x"}"#
        XCTAssertEqual(try RecordJSON.acknowledged(Data(done.utf8)), Data(done.utf8))
    }
}
