import Foundation

/// The sessions the user marked as completed in Claude Desktop.
///
/// For a session on this Mac the app keeps that mark only in its web view's local storage, which it empties
/// when the account changes, and leaves the record saying the session still waits. This reads the mark so it
/// can be written into the records instead. The storage is a LevelDB folder; it is only ever read.
public enum ClaudeAcknowledgements {
    /// Chromium's key for `epitaxy-awaiting-ack-v1` of the claude.ai origin.
    static let key = Array("_https://claude.ai\u{0}\u{1}epitaxy-awaiting-ack-v1".utf8)

    /// Session id to the time (ms) up to which it was acknowledged. Empty when the folder, the entry, or its
    /// format is not what this expects.
    public static func read(_ directory: URL) -> [String: Double] {
        guard let value = LevelDBReader.value(for: key, in: directory), let text = decode(value),
              let root = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let state = root["state"] as? [String: Any],
              let acked = state["ackedAt"] as? [String: Any] else { return [:] }
        return acked.compactMapValues { ($0 as? NSNumber)?.doubleValue }
    }

    /// Chromium prefixes a stored string with its encoding: 0 for UTF-16LE, 1 for Latin-1.
    private static func decode(_ value: [UInt8]) -> String? {
        switch value.first {
        case 0: String(bytes: value.dropFirst(), encoding: .utf16LittleEndian)
        case 1: String(bytes: value.dropFirst(), encoding: .isoLatin1)
        default: nil
        }
    }
}

/// Just enough of the LevelDB format to look one key up: the write-ahead logs and the sorted tables, with
/// Snappy blocks. Every read is bounds checked, and anything unexpected is skipped.
enum LevelDBReader {
    private struct Malformed: Error {}

    /// The newest version of a key; a nil value is a deletion.
    private struct Latest {
        var sequence: UInt64 = 0
        var value: [UInt8]?
        var found = false

        mutating func offer(_ sequence: UInt64, _ value: [UInt8]?) {
            if found, sequence < self.sequence { return }
            self.sequence = sequence; self.value = value; found = true
        }
    }

    static func value(for key: [UInt8], in directory: URL) -> [UInt8]? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return nil }
        var latest = Latest()
        for name in names {
            let isLog = name.hasSuffix(".log")
            guard isLog || name.hasSuffix(".ldb"),
                  let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { continue }
            let bytes = [UInt8](data)
            // A file cut short (the app is writing it) still yields what came before the cut.
            if isLog { try? scanLog(bytes, key, &latest) } else { try? scanTable(bytes, key, &latest) }
        }
        return latest.value
    }

    // MARK: - write-ahead log

    private static func scanLog(_ b: [UInt8], _ key: [UInt8], _ latest: inout Latest) throws {
        let blockSize = 32768, headerSize = 7
        var i = 0
        var record: [UInt8] = []
        while i + headerSize <= b.count {
            let left = blockSize - i % blockSize
            if left < headerSize { i += left; continue }
            let length = Int(b[i + 4]) | Int(b[i + 5]) << 8
            let type = b[i + 6]
            let payload = try slice(b, i + headerSize, length)
            i += headerSize + length
            // 1 full, 2 first, 3 middle, 4 last.
            if type == 1 || type == 2 { record = Array(payload) } else { record += payload }
            if type == 1 || type == 4 { try scanBatch(record, key, &latest) }
        }
    }

    private static func scanBatch(_ b: [UInt8], _ key: [UInt8], _ latest: inout Latest) throws {
        guard b.count >= 12 else { return }
        let first = try fixed(b, 0, 8)
        var i = 12
        for n in 0..<(try fixed(b, 8, 4)) {
            guard i < b.count else { throw Malformed() }
            let isPut = b[i] != 0
            i += 1
            let name = try lengthPrefixed(b, &i)
            let value = isPut ? try lengthPrefixed(b, &i) : nil
            if name.elementsEqual(key) { latest.offer(first + n, value.map(Array.init)) }
        }
    }

    // MARK: - sorted table

    private static func scanTable(_ b: [UInt8], _ key: [UInt8], _ latest: inout Latest) throws {
        guard b.count >= 48 else { return }
        var i = b.count - 48
        _ = try varint(b, &i); _ = try varint(b, &i) // the meta index, not needed
        let index = try block(b, offset: try length(b, &i), size: try length(b, &i))
        for (separator, handle) in try entries(index) {
            // An index key is at or after the last key of its block and before the first of the next.
            let last = try userKey(separator)
            if last.lexicographicallyPrecedes(key) { continue }
            var j = 0
            let data = try block(b, offset: try length(handle, &j), size: try length(handle, &j))
            for entry in try entries(data) where try userKey(entry.key).elementsEqual(key) {
                let trailer = try fixed(entry.key, entry.key.count - 8, 8)
                latest.offer(trailer >> 8, trailer & 0xff == 0 ? nil : entry.value)
            }
            // Versions of one key can run on into the next block.
            if key.lexicographicallyPrecedes(last) { break }
        }
    }

    /// A stored key is the key itself followed by its sequence number and kind.
    private static func userKey(_ stored: [UInt8]) throws -> ArraySlice<UInt8> {
        guard stored.count >= 8 else { throw Malformed() }
        return stored.dropLast(8)
    }

    private static func block(_ b: [UInt8], offset: Int, size: Int) throws -> [UInt8] {
        let raw = try slice(b, offset, size)
        guard offset + size < b.count else { throw Malformed() }
        switch b[offset + size] {
        case 0: return Array(raw)
        case 1: return try unsnappy(Array(raw))
        default: throw Malformed()
        }
    }

    private static func entries(_ b: [UInt8]) throws -> [(key: [UInt8], value: [UInt8])] {
        guard b.count >= 4 else { throw Malformed() }
        let restarts = Int(try fixed(b, b.count - 4, 4))
        let end = b.count - 4 - 4 * restarts
        guard end >= 0 else { throw Malformed() }
        var result: [(key: [UInt8], value: [UInt8])] = []
        var key: [UInt8] = []
        var i = 0
        while i < end {
            let shared = try length(b, &i), unshared = try length(b, &i), size = try length(b, &i)
            guard shared <= key.count else { throw Malformed() }
            key = Array(key.prefix(shared)) + (try slice(b, i, unshared))
            i += unshared
            result.append((key, Array(try slice(b, i, size))))
            i += size
        }
        return result
    }

    static func unsnappy(_ b: [UInt8]) throws -> [UInt8] {
        var i = 0
        let expected = try length(b, &i)
        var out: [UInt8] = []
        while i < b.count {
            let tag = Int(b[i])
            i += 1
            if tag & 3 == 0 {
                var count = tag >> 2
                if count >= 60 {
                    let width = count - 59
                    count = Int(try fixed(b, i, width))
                    i += width
                }
                out += try slice(b, i, count + 1)
                i += count + 1
                continue
            }
            let count: Int, back: Int
            if tag & 3 == 1 {
                count = (tag >> 2 & 7) + 4
                back = (tag >> 5) << 8 | Int(try fixed(b, i, 1))
                i += 1
            } else {
                let width = tag & 3 == 2 ? 2 : 4
                count = (tag >> 2) + 1
                back = Int(try fixed(b, i, width))
                i += width
            }
            guard back > 0, back <= out.count, out.count + count <= expected else { throw Malformed() }
            for _ in 0..<count { out.append(out[out.count - back]) }
        }
        guard out.count == expected else { throw Malformed() }
        return out
    }

    // MARK: - numbers

    private static func slice(_ b: [UInt8], _ start: Int, _ count: Int) throws -> ArraySlice<UInt8> {
        guard start >= 0, count >= 0, start <= b.count, count <= b.count - start else { throw Malformed() }
        return b[start..<(start + count)]
    }

    /// Little-endian, up to 8 bytes.
    private static func fixed(_ b: [UInt8], _ start: Int, _ width: Int) throws -> UInt64 {
        try slice(b, start, width).reversed().reduce(0) { $0 << 8 | UInt64($1) }
    }

    private static func varint(_ b: [UInt8], _ i: inout Int) throws -> UInt64 {
        var result: UInt64 = 0
        for shift in stride(from: 0, to: 64, by: 7) {
            guard i < b.count else { throw Malformed() }
            let byte = b[i]
            i += 1
            result |= UInt64(byte & 0x7f) << shift
            if byte < 0x80 { return result }
        }
        throw Malformed()
    }

    /// A varint that sizes or places something in a file, so it is held to a sane bound.
    private static func length(_ b: [UInt8], _ i: inout Int) throws -> Int {
        let value = try varint(b, &i)
        guard value <= 1 << 28 else { throw Malformed() }
        return Int(value)
    }

    private static func lengthPrefixed(_ b: [UInt8], _ i: inout Int) throws -> ArraySlice<UInt8> {
        let count = try length(b, &i)
        let result = try slice(b, i, count)
        i += count
        return result
    }
}
