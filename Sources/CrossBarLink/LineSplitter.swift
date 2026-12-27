import Foundation

/// Cuts what comes through a pipe into lines. A line longer than `limit` is left out.
struct LineSplitter {
    let limit: Int
    private var rest = Data()
    private var isSkipping = false
    /// How many lines were too long.
    private(set) var skipped = 0

    init(limit: Int) { self.limit = limit }

    mutating func add(_ data: Data) -> [Data] {
        var lines: [Data] = []
        var next = data[...]
        while let end = next.firstIndex(of: 0x0A) {
            append(next[..<end])
            if !isSkipping, !rest.isEmpty { lines.append(rest) }
            rest = Data()
            isSkipping = false
            next = next[(end + 1)...]
        }
        append(next)
        return lines
    }

    private mutating func append(_ part: Data) {
        guard !isSkipping else { return }
        guard rest.count + part.count <= limit else {
            rest = Data()
            isSkipping = true
            skipped += 1
            return
        }
        rest.append(part)
    }
}
