import Foundation

/// A session as far as it is known without opening its file.
struct SessionCandidate: Sendable {
    let lastActivity: Date
    /// Of two copies of a session with the same date, the one with the lower path is shown.
    let path: String
    /// Nil when the file can't be read or holds no session.
    let read: @Sendable () -> SessionSummary?
}

/// The sessions there were at one moment, handed out from newest to oldest.
public struct SessionListing: Sendable {
    /// Newest first.
    private var candidates: ArraySlice<SessionCandidate>
    /// Read, but not handed out yet.
    private var ready: [SessionSummary] = []
    private var seen: Set<String> = []

    init(_ candidates: [SessionCandidate]) {
        self.candidates = candidates.sorted {
            $0.lastActivity != $1.lastActivity ? $0.lastActivity > $1.lastActivity : $0.path < $1.path
        }[...]
    }

    /// Whether there are more after those that `next` returned.
    public var hasMore: Bool { !ready.isEmpty }

    /// Reads files until there are `count` sessions, and one more to know whether that was all.
    public mutating func next(_ count: Int) -> [SessionSummary] {
        while ready.count <= count, let newest = candidates.first {
            let sameTime = candidates.prefix { $0.lastActivity == newest.lastActivity }
            candidates = candidates.dropFirst(sameTime.count)
            ready += sameTime.compactMap { $0.read() }.filter { seen.insert($0.id).inserted }.sorted { $0.id < $1.id }
        }
        // A slice keeps all of its array.
        if candidates.isEmpty { candidates = [] }
        defer { ready.removeFirst(min(count, ready.count)) }
        return Array(ready.prefix(count))
    }
}
