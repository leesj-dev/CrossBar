import CryptoKit
import XCTest
@testable import CrossBarSessions

final class SessionScannerTests: XCTestCase {
    private typealias F = SessionsFixture // swiftlint:disable:this type_name
    private let fm = FileManager.default

    func test_findsFoldersAndValidRecords() throws {
        let f = try F()
        try f.writeRecord(F.keyA, F.sid(1), lastActivityAt: 5, archived: true, mtime: Date(timeIntervalSince1970: 2000))
        try f.writeRecord(F.keyB, F.sid(2))
        let scan = try SessionScanner.scan(root: f.root)
        XCTAssertEqual(scan.folders.map(\.key), [F.keyA, F.keyB])
        let rec = try XCTUnwrap(scan.folders[0].records[F.sid(1)])
        XCTAssertEqual(rec.lastActivityAt, 5)
        XCTAssertTrue(rec.isArchived)
        XCTAssertEqual(rec.mtimeMs, 2_000_000)
        XCTAssertEqual(Int(rec.signature.size), try rec.loadBytes().count)
        XCTAssertEqual(scan.fileCount, 2)
        XCTAssertEqual(scan.validCount, 2)
    }

    func test_missingRootScansAsEmpty() throws {
        let f = try F()
        let scan = try SessionScanner.scan(root: f.root.appendingPathComponent("nope"))
        XCTAssertTrue(scan.folders.isEmpty)
        XCTAssertEqual(scan.fileCount, 0)
    }

    func test_ignoresNonUUIDDirectoriesAndOtherFiles() throws {
        let f = try F()
        let dir = try f.folder(F.keyA)
        try fm.createDirectory(at: f.root.appendingPathComponent("imported-staging"), withIntermediateDirectories: true)
        try fm.createDirectory(at: f.root.appendingPathComponent(F.acctA).appendingPathComponent("not-a-uuid"), withIntermediateDirectories: true)
        try f.write(Data("{}".utf8), to: dir, name: "scheduled-tasks.json")
        try f.write(Data("{}".utf8), to: dir, name: "local_short.json")
        let scan = try SessionScanner.scan(root: f.root)
        XCTAssertEqual(scan.folders.map(\.key), [F.keyA])
        XCTAssertTrue(scan.folders[0].records.isEmpty)
        XCTAssertEqual(scan.fileCount, 0)
    }

    func test_acceptsUppercaseNames() throws {
        let f = try F()
        let key = F.keyA.uppercased()
        let id = "local_" + String(F.sid(3).dropFirst(6)).uppercased()
        let dir = try f.folder(key)
        try f.write(F.record(id: id), to: dir, name: "\(id).json")
        let scan = try SessionScanner.scan(root: f.root)
        XCTAssertEqual(scan.folders.map(\.key), [key])
        XCTAssertEqual(scan.validCount, 1)
    }

    func test_ignoresSymlinkedFolder() throws {
        let f = try F()
        try f.writeRecord(F.keyA, F.sid(1))
        let acct = f.root.appendingPathComponent(F.acctB)
        try fm.createDirectory(at: acct, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: acct.appendingPathComponent(F.orgB), withDestinationURL: f.root.appendingPathComponent(F.keyA))
        XCTAssertEqual(try SessionScanner.scan(root: f.root).folders.map(\.key), [F.keyA])
    }

    func test_marksUnusableRecordsInvalidWithReason() throws {
        let f = try F()
        let dir = try f.folder(F.keyA)
        let good = try f.writeRecord(F.keyA, F.sid(1))
        try f.write(Data("{not json".utf8), to: dir, name: "\(F.sid(2)).json")
        try f.write(F.record(id: F.sid(9)), to: dir, name: "\(F.sid(3)).json")
        try f.write(Data("[]".utf8), to: dir, name: "\(F.sid(4)).json")
        try fm.createSymbolicLink(at: dir.appendingPathComponent("\(F.sid(5)).json"), withDestinationURL: good)
        let linked = try f.writeRecord(F.keyA, F.sid(6))
        try fm.linkItem(at: linked, to: f.root.appendingPathComponent("extra-link"))
        try f.write(F.record(id: F.sid(7), extra: "\"pad\":\"\(String(repeating: "x", count: 500))\""), to: dir, name: "\(F.sid(7)).json")
        let folder = try SessionScanner.scan(root: f.root, maxBytes: 300).folders[0]
        XCTAssertEqual(Set(folder.records.keys), [F.sid(1)])
        XCTAssertEqual(folder.invalid, [
            F.sid(2): "bad-json", F.sid(3): "id-mismatch", F.sid(4): "not-object",
            F.sid(5): "not-regular", F.sid(6): "hardlink", F.sid(7): "oversized"
        ])
    }

    func test_countsFilesAndValidRecords() throws {
        let f = try F()
        try f.writeRecord(F.keyA, F.sid(1))
        try f.write(Data("nope".utf8), to: try f.folder(F.keyA), name: "\(F.sid(2)).json")
        let scan = try SessionScanner.scan(root: f.root)
        XCTAssertEqual(scan.fileCount, 2)
        XCTAssertEqual(scan.validCount, 1)
    }

    func test_readsKnownHint() throws {
        let f = try F()
        try f.writeRecord(F.keyA, F.sid(1))
        let hint = "{\"v\":1,\"archived\":[\"\(F.sid(1))\"]}"
        try f.write(Data(hint.utf8), to: try f.folder(F.keyA), name: SessionScanner.hintFile)
        try f.write(Data(#"{"v":2,"things":[]}"#.utf8), to: try f.folder(F.keyB), name: SessionScanner.hintFile)
        let folders = try SessionScanner.scan(root: f.root).folders
        XCTAssertEqual(folders[0].hint, ArchiveHint(exists: true, known: true, ids: [F.sid(1)]))
        XCTAssertEqual(folders[1].hint, ArchiveHint(exists: true, known: false, ids: []))
    }

    func test_hintWithMoreInItIsNotKnown() throws {
        let f = try F()
        try f.writeRecord(F.keyA, F.sid(1))
        try f.write(Data(#"{"v":1,"archived":[],"pinned":["x"]}"#.utf8), to: try f.folder(F.keyA), name: SessionScanner.hintFile)
        XCTAssertEqual(try SessionScanner.scan(root: f.root).folders[0].hint, ArchiveHint(exists: true, known: false, ids: []))
    }

    func test_reportsNoHintWhenAbsent() throws {
        let f = try F()
        try f.writeRecord(F.keyA, F.sid(1))
        XCTAssertEqual(try SessionScanner.scan(root: f.root).folders[0].hint, ArchiveHint(exists: false, known: false, ids: []))
    }

    func test_listNamesReturnsNilForAFolderThatVanishedOrBecameAFile() throws {
        let f = try F()
        XCTAssertNil(try SessionScanner.listNames(f.root.appendingPathComponent("gone")))
        let file = try f.write(Data("x".utf8), to: f.root, name: "plain")
        XCTAssertNil(try SessionScanner.listNames(file))
        XCTAssertEqual(try SessionScanner.listNames(f.root), ["plain"])
    }

    func test_recordSizeIsTheLengthOfWhatWasRead() throws {
        let f = try F()
        try f.writeRecord(F.keyA, F.sid(1), lastActivityAt: 12345)
        let scan = try SessionScanner.scan(root: f.root)
        let rec = try XCTUnwrap(scan.folders.first?.records[F.sid(1)])
        XCTAssertEqual(Int(rec.signature.size), try rec.loadBytes().count)
    }

    func test_cachedScanReusesUnchangedRecordsAndRereadsRewrittenOnes() throws {
        let f = try F()
        let when = Date(timeIntervalSince1970: 2000)
        let url = try f.writeRecord(F.keyA, F.sid(1), lastActivityAt: 5, mtime: when)
        try f.writeRecord(F.keyA, F.sid(2), lastActivityAt: 6)
        var cache = SessionScanCache()
        let first = try SessionScanner.scan(root: f.root, cache: &cache)
        XCTAssertEqual(cache.count, 2)
        XCTAssertEqual(first.parsedCount, 2)
        let again = try SessionScanner.scan(root: f.root, cache: &cache)
        XCTAssertEqual(again.folders, first.folders)
        XCTAssertEqual(again.parsedCount, 0, "unchanged files are not read again")

        // Same size and the same modification time: only the change time tells the rewrite apart.
        try f.writeRecord(F.keyA, F.sid(1), lastActivityAt: 7, mtime: when)
        let rewritten = try SessionScanner.scan(root: f.root, cache: &cache)
        XCTAssertEqual(rewritten.folders[0].records[F.sid(1)]?.lastActivityAt, 7)
        XCTAssertEqual(rewritten.parsedCount, 1)

        try fm.removeItem(at: url)
        _ = try SessionScanner.scan(root: f.root, cache: &cache)
        XCTAssertEqual(cache.count, 1, "a removed file leaves the cache")
    }

    func test_loadBytesRefusesAFileThatChangedSinceTheScan() throws {
        let f = try F()
        try f.writeRecord(F.keyA, F.sid(1), lastActivityAt: 5)
        let rec = try XCTUnwrap(try SessionScanner.scan(root: f.root).folders[0].records[F.sid(1)])
        XCTAssertNil(rec.contents, "a scanned record does not keep its bytes in memory")
        XCTAssertEqual(SessionRecord.digest(of: try rec.loadBytes()), rec.digest)
        try f.writeRecord(F.keyA, F.sid(1), lastActivityAt: 9)
        XCTAssertThrowsError(try rec.loadBytes()) { XCTAssertTrue($0 is SessionRecord.ChangedSinceScan) }
    }

    func test_recordIDAgreesWithTheRecordNamePattern() {
        let u = "0a1b2c3d-4e5f-6789-abcd-ef0123456789"
        let names = ["local_\(u).json", "LOCAL_\(u.uppercased()).JSON", "Local_\(u).Json", "local_\(u).json.tmp",
                     "x_local_\(u).json", "local_\(u)", "local_\(u.replacingOccurrences(of: "-", with: "_")).json",
                     "local_0a1b2c3d-4e5f-6789-abcd-ef012345678g.json", "local_\(u)x.json", "\(u).json", "",
                     "local_0a1b2c3d4-e5f-6789-abcd-ef0123456789.json", "archived-sessions.idx", "lócal_\(u).json"]
        for name in names {
            XCTAssertEqual(SessionScanner.recordID(name), SessionScanner.firstGroup(SessionScanner.recordName, name), name)
        }
    }
}

extension SessionRecord {
    fileprivate static func digest(of bytes: Data) -> Data { Data(SHA256.hash(data: bytes)) }
}

extension SessionScanner {
    // swiftlint:disable:next force_try
    fileprivate static let recordName = try! NSRegularExpression(pattern: "^(local_\(uuid))\\.json$", options: .caseInsensitive)

    fileprivate static func firstGroup(_ re: NSRegularExpression, _ s: String) -> String? {
        let range = NSRange(s.startIndex..., in: s)
        guard let m = re.firstMatch(in: s, range: range), let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }
}
