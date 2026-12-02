import Foundation

public enum RecordJSON {
    public struct NotAnObject: Error, Equatable {}
    /// The record's `isArchived` is an object or array; editing it in place would leave a duplicate key.
    public struct UnsupportedFlag: Error, Equatable {}

    /// Sets the top-level `isArchived` flag by editing the bytes in place, because re-serializing would
    /// reorder keys and change formatting. Returns the same bytes when the flag already has that value.
    public static func withArchived(_ bytes: Data, _ isArchived: Bool) throws -> Data {
        guard let parsed = try? JSONSerialization.jsonObject(with: bytes, options: [.fragmentsAllowed]),
              let object = parsed as? [String: Any] else { throw NotAnObject() }
        if object["isArchived"] is [String: Any] || object["isArchived"] is [Any] { throw UnsupportedFlag() }
        if (object["isArchived"] as? NSNumber).map(isBool) == true, (object["isArchived"] as? Bool) == isArchived {
            return bytes
        }
        if object["isArchived"] == nil, !isArchived { return bytes }

        let literal = Array((isArchived ? "true" : "false").utf8)
        let b = [UInt8](bytes)
        let spans = topLevelFlagValues(b)
        var out = b
        if spans.isEmpty {
            guard let close = b.lastIndex(where: { !isSpace($0) }), b[close] == UInt8(ascii: "}"),
                  let open = b.firstIndex(where: { !isSpace($0) }), b[open] == UInt8(ascii: "{") else { throw NotAnObject() }
            let isEmpty = b[(open + 1)..<close].allSatisfy(isSpace)
            out.insert(contentsOf: Array(((isEmpty ? "" : ",") + "\"isArchived\":").utf8) + literal, at: close)
        } else {
            for span in spans.reversed() { out.replaceSubrange(span, with: literal) }
        }
        return Data(out)
    }

    private static func isBool(_ n: NSNumber) -> Bool { CFGetTypeID(n) == CFBooleanGetTypeID() }
    private static func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D }

    /// Byte ranges of the values of every depth-1 key named `isArchived`.
    private static func topLevelFlagValues(_ b: [UInt8]) -> [Range<Int>] {
        var spans: [Range<Int>] = []
        var depth = 0
        var i = 0
        func stringEnd(from start: Int) -> Int { // index just past the closing quote
            var j = start + 1
            while j < b.count {
                if b[j] == UInt8(ascii: "\\") { j += 2; continue }
                if b[j] == UInt8(ascii: "\"") { return j + 1 }
                j += 1
            }
            return b.count
        }
        func skipSpace(_ j: Int) -> Int {
            var j = j
            while j < b.count, isSpace(b[j]) { j += 1 }
            return j
        }
        while i < b.count {
            let c = b[i]
            switch c {
            case UInt8(ascii: "{"), UInt8(ascii: "["): depth += 1; i += 1
            case UInt8(ascii: "}"), UInt8(ascii: "]"): depth -= 1; i += 1
            case UInt8(ascii: "\""):
                let end = stringEnd(from: i)
                let colon = skipSpace(end)
                if depth == 1, colon < b.count, b[colon] == UInt8(ascii: ":"), keyName(b[i..<end]) == "isArchived" {
                    let start = skipSpace(colon + 1)
                    if let valueEnd = scalarEnd(b, start) { spans.append(start..<valueEnd) }
                }
                i = end
            default: i += 1
            }
        }
        return spans
    }

    private static func keyName(_ raw: ArraySlice<UInt8>) -> String? {
        if !raw.contains(UInt8(ascii: "\\")) { return String(decoding: raw.dropFirst().dropLast(), as: UTF8.self) }
        return (try? JSONSerialization.jsonObject(with: Data(raw), options: [.fragmentsAllowed])) as? String
    }

    /// End of a scalar value starting at `start`; nil for objects and arrays, which are left alone.
    private static func scalarEnd(_ b: [UInt8], _ start: Int) -> Int? {
        guard start < b.count, b[start] != UInt8(ascii: "{"), b[start] != UInt8(ascii: "[") else { return nil }
        var j = start
        if b[start] == UInt8(ascii: "\"") {
            j += 1
            while j < b.count {
                if b[j] == UInt8(ascii: "\\") { j += 2; continue }
                if b[j] == UInt8(ascii: "\"") { return j + 1 }
                j += 1
            }
            return nil
        }
        while j < b.count, !isSpace(b[j]), b[j] != UInt8(ascii: ","), b[j] != UInt8(ascii: "}") { j += 1 }
        return j
    }
}
