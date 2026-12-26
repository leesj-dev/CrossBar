import CrossBarFiles
import Foundation

/// A change that began to replace an app's sign-in and isn't known to have ended well. It names accounts by
/// key only and holds nothing of their sign-ins.
public struct UnfinishedChange: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        /// The sign-in is being replaced, or the app is opening with the new one.
        case changing
        /// The change failed, and the previous sign-in could not be put back.
        case notPutBack
    }

    /// Nil when the app was signed out.
    public var previous: AccountKey?
    /// Nil when the app was being signed out for its sign-in screen.
    public var target: AccountKey?
    public var phase: Phase
    /// When it came to this phase.
    public var since: Date
}

/// Which changes are under way, in a private file beside the lock file. An app has an entry from right before
/// its sign-in is first touched until the change, or the way back, has been checked. One that is still there
/// when nobody holds the lock belongs to a change that was cut short. Only the holder of the lock uses this.
struct ChangeJournal: Sendable {
    let url: URL

    init(beside lockFile: URL) { url = lockFile.deletingLastPathComponent().appendingPathComponent(".changes.json") }

    /// Throws for an entry that can't be read, such as one with a phase of a later version. It holds up only its
    /// own app.
    func entry(_ app: SeatApp) throws -> UnfinishedChange? {
        guard let entry = try entries()[app.rawValue] else { return nil }
        guard let data = try? JSONSerialization.data(withJSONObject: entry, options: .fragmentsAllowed),
              let change = try? JSONDecoder().decode(UnfinishedChange.self, from: data) else { throw unreadable }
        return change
    }

    /// Throws unless the entry is on the disk, so nothing is replaced without one.
    func begin(_ app: SeatApp, from previous: AccountKey?, to target: AccountKey?, now: Date) throws {
        do {
            try set(app, UnfinishedChange(previous: previous, target: target, phase: .changing, since: now))
        } catch {
            throw SeatError(reason(error) + " Nothing was changed.")
        }
    }

    func markNotPutBack(_ app: SeatApp, target: AccountKey, now: Date) throws {
        var entry = try entry(app) ?? UnfinishedChange(previous: nil, target: target, phase: .notPutBack, since: now)
        entry.phase = .notPutBack
        entry.since = now
        try set(app, entry)
    }

    func clear(_ app: SeatApp) throws {
        guard try entry(app) != nil else { return }
        try set(app, nil)
    }

    private func set(_ app: SeatApp, _ entry: UnfinishedChange?) throws {
        var entries = try entries()
        do {
            entries[app.rawValue] = try entry.map { try JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) }
            if entries.isEmpty {
                try FileManager.default.removeItem(at: url)
            } else {
                let data = try JSONSerialization.data(withJSONObject: entries, options: .sortedKeys)
                try writePrivate(data, to: url, flushed: true)
            }
        } catch {
            throw SeatError("CrossBar could not write its record of account changes.")
        }
    }

    /// A record that can't be read at all may name any app, so it holds up all of them.
    private func entries() throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        guard let entries = (try? Data(contentsOf: url)).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] else {
            throw unreadable
        }
        return entries
    }

    private var unreadable: SeatError {
        SeatError("CrossBar could not read its record of account changes. Check that every app is signed in to the right account, then delete \(url.path).")
    }
}
