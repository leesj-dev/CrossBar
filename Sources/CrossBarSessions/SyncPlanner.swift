import Foundation

public enum HeldResolution: String, Sendable { case delete, restore }

public enum SyncAction: Equatable, Sendable {
    case create(folder: String, id: String, from: String, archived: Bool?)
    case overwrite(folder: String, id: String, from: String, archived: Bool?)
    case trash(folder: String, id: String)
    case hint(folder: String, ids: [String])

    var isHint: Bool {
        if case .hint = self { return true }
        return false
    }

    public var folder: String {
        switch self {
        case .create(let folder, _, _, _), .overwrite(let folder, _, _, _), .trash(let folder, _), .hint(let folder, _): folder
        }
    }
}

public struct SyncPlan: Equatable, Sendable {
    public var abort: String?
    public var actions: [SyncAction]
    public var deferred: [SyncAction]
    public var tombstones: [String: Double]
    public var held: [String: [String]]
    public var notes: [String]
    public var archived: [String]
    /// Sessions whose records are written as marked completed.
    public var acknowledged: Set<String>

    public init(abort: String? = nil, actions: [SyncAction] = [], deferred: [SyncAction] = [],
                tombstones: [String: Double] = [:], held: [String: [String]] = [:],
                notes: [String] = [], archived: [String] = [], acknowledged: Set<String> = []) {
        self.acknowledged = acknowledged
        self.abort = abort; self.actions = actions; self.deferred = deferred
        self.tombstones = tombstones; self.held = held; self.notes = notes; self.archived = archived
    }
}

public enum SyncPlanner {
    /// More than this many sessions vanishing from one folder in one pass looks like a reset, not a user deleting.
    public static let bulkLimit = 5

    /// Archiving changes neither lastActivityAt nor anything else the winner is chosen by, and Claude
    /// rewrites the open account's records from memory with new file times, so the newest copy is
    /// often one that has not seen an archive yet. The archive flag is therefore decided on its own:
    /// each folder's flag is compared with what that folder held after the last pass, and a folder
    /// whose flag changed is where the user archived or unarchived, so that value goes everywhere.
    private struct Memory {
        var consensus: Set<String>
        var folders: [String: Set<String>]
        var known: [String: Set<String>]
        var seen: Set<String>

        init?(_ state: SyncState) {
            guard let archive = state.archive else { return nil }
            consensus = Set(archive.consensus)
            folders = archive.folders.mapValues(Set.init)
            known = state.known.mapValues(Set.init)
            seen = known.values.reduce(into: []) { $0.formUnion($1) }
        }
    }

    private struct Copy { var key: String; var copy: SessionRecord }

    private static func decideArchived(_ id: String, _ copies: [Copy], _ memory: Memory?) -> Bool {
        if let memory {
            let changed = copies.filter { c in
                guard let before = memory.folders[c.key], memory.known[c.key]?.contains(id) == true else { return false }
                return before.contains(id) != c.copy.isArchived
            }
            // Two folders changed in opposite directions since the last pass: the later file is the later change.
            if let first = changed.first {
                return changed.dropFirst().reduce(first) { $1.copy.mtimeMs > $0.copy.mtimeMs ? $1 : $0 }.copy.isArchived
            }
            if memory.seen.contains(id) { return memory.consensus.contains(id) }
        }
        // A session seen for the first time: an archive in any folder is taken as the latest word.
        return copies.contains { $0.copy.isArchived }
    }

    /// Decides what the sessions that vanished since the last pass were: deleted, or gone with a folder that
    /// was reset, which holds them for review. Then applies the user's answer about the held ones.
    private static func settleDeletions(
        _ folders: [SessionFolder], _ byKey: [String: SessionFolder], _ state: SyncState, now: Double,
        _ heldResolution: HeldResolution?,
        _ tombstones: inout [String: Double], _ held: inout [String: [String]], _ notes: inout [String]
    ) {
        for key in state.known.keys.sorted() {
            let knownIds = state.known[key] ?? []
            let folder = byKey[key]
            let already = Set(held[key] ?? [])
            let vanished = knownIds.filter { id in
                !(folder.map { $0.records[id] != nil || $0.invalid[id] != nil } ?? false)
                    && tombstones[id] == nil && !already.contains(id)
            }
            if vanished.isEmpty { continue }
            if folder == nil || vanished.count > bulkLimit {
                held[key] = (Array(already) + vanished).sorted()
                notes.append("\(vanished.count) sessions vanished from \(key) at once; held for review")
            } else {
                for id in vanished { tombstones[id] = now }
            }
        }

        switch heldResolution {
        case .delete:
            for key in held.keys.sorted() { for id in held[key] ?? [] where tombstones[id] == nil { tombstones[id] = now } }
            held = [:]
        case .restore:
            held = [:]
        case nil:
            break
        }

        for (id, deletedAt) in tombstones where folders.contains(where: { ($0.records[id]?.mtimeMs ?? 0) > deletedAt }) {
            tombstones[id] = nil
        }

        for key in held.keys.sorted() {
            let rest = (held[key] ?? []).filter { tombstones[$0] == nil }
            held[key] = rest.isEmpty ? nil : rest
        }
    }

    /// The copy with the latest activity; of equally recent ones, the one written last.
    private static func newest(_ copies: [Copy]) -> Copy {
        copies.dropFirst().reduce(copies[0]) { winner, c in
            let isNewer = c.copy.lastActivityAt > winner.copy.lastActivityAt
                || (c.copy.lastActivityAt == winner.copy.lastActivityAt && c.copy.mtimeMs > winner.copy.mtimeMs)
            return isNewer ? c : winner
        }
    }

    /// The lists of archived sessions to rewrite in the folders that `actions` change.
    private static func hints(
        _ folders: [SessionFolder], _ byKey: [String: SessionFolder], after actions: [SyncAction], _ protectedKeys: Set<String>
    ) -> [SyncAction] {
        var hints: [SyncAction] = []
        for f in folders {
            if protectedKeys.contains(f.key) || !f.hint.exists || !f.hint.known { continue }
            let mine = actions.filter { $0.folder == f.key }
            if mine.isEmpty { continue }
            var flags = f.records.mapValues(\.isArchived)
            for action in mine {
                switch action {
                case .trash(_, let id): flags[id] = nil
                case .create(_, let id, let from, let flag), .overwrite(_, let id, let from, let flag):
                    flags[id] = flag ?? byKey[from]?.records[id]?.isArchived ?? false
                case .hint: break
                }
            }
            let want = flags.filter(\.value).map(\.key).sorted()
            if want != f.hint.ids { hints.append(.hint(folder: f.key, ids: want)) }
        }
        return hints
    }

    /// Pure decision step: given what is on disk and what was remembered, say what to change.
    public static func plan(folders unsorted: [SessionFolder], state: SyncState, protectedKeys: Set<String>,
                            now: Double, heldResolution: HeldResolution?) -> SyncPlan {
        let folders = unsorted.sorted { $0.key < $1.key }
        var actions: [SyncAction] = []
        var deferred: [SyncAction] = []
        var notes: [String] = []
        var tombstones = state.tombstones
        var held = state.held

        let files = folders.reduce(0) { $0 + $1.records.count + $1.invalid.count }
        let valid = folders.reduce(0) { $0 + $1.records.count }
        if files > 0, valid * 2 < files {
            return SyncPlan(abort: "only \(valid) of \(files) record files are readable", tombstones: tombstones, held: held)
        }

        let byKey = Dictionary(folders.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })

        settleDeletions(folders, byKey, state, now: now, heldResolution, &tombstones, &held, &notes)

        func push(_ action: SyncAction, protected: Bool) {
            if protected { deferred.append(action) } else { actions.append(action) }
        }

        let memory = Memory(state)
        var archived: [String] = []
        var acknowledged: Set<String> = []
        let ids = Set(folders.flatMap { $0.records.keys }).sorted()
        for id in ids {
            if tombstones[id] != nil {
                for f in folders where f.records[id] != nil {
                    push(.trash(folder: f.key, id: id), protected: protectedKeys.contains(f.key))
                }
                continue
            }
            let copies = folders.compactMap { f in f.records[id].map { Copy(key: f.key, copy: $0) } }
            let winner = newest(copies)
            let isArchived = decideArchived(id, copies, memory)
            // The winner's content, with the archive flag decided above.
            let patch: Bool? = winner.copy.isArchived == isArchived ? nil : isArchived
            // Marked completed, yet the record to be kept still says it waits.
            let acknowledge = winner.copy.waitingSince.map { (state.acknowledged?[id] ?? -.infinity) >= $0 } ?? false
            let desired: Digest256
            if patch != nil || acknowledge {
                do {
                    var bytes = try winner.copy.loadBytes()
                    if let patch { bytes = try RecordJSON.withArchived(bytes, patch) }
                    if acknowledge { bytes = try RecordJSON.acknowledged(bytes) }
                    desired = Digest256.of(bytes)
                } catch is SessionRecord.ChangedSinceScan {
                    notes.append("\(id): changed while it was being read; left for the next pass")
                    continue
                } catch {
                    notes.append("\(id): archive flag could not be applied; left alone")
                    continue
                }
            } else {
                desired = winner.copy.digest256
            }
            // Only after the winner's bytes could be patched: a skipped session stays out of the consensus.
            if isArchived { archived.append(id) }
            if acknowledge { acknowledged.insert(id) }
            for f in folders {
                let mine = f.records[id]
                if f.key == winner.key {
                    if mine?.digest256 != desired {
                        push(.overwrite(folder: f.key, id: id, from: winner.key, archived: patch), protected: protectedKeys.contains(f.key))
                    }
                    continue
                }
                if let reason = f.invalid[id] {
                    notes.append("\(f.key) has an unreadable copy of \(id) (\(reason)); left alone")
                    continue
                }
                if held[f.key]?.contains(id) == true { continue }
                if mine == nil {
                    actions.append(.create(folder: f.key, id: id, from: winner.key, archived: patch))
                } else if mine?.digest256 != desired {
                    push(.overwrite(folder: f.key, id: id, from: winner.key, archived: patch), protected: protectedKeys.contains(f.key))
                }
            }
        }

        actions += hints(folders, byKey, after: actions, protectedKeys)

        return SyncPlan(abort: nil, actions: actions, deferred: deferred, tombstones: tombstones,
                        held: held, notes: notes, archived: archived, acknowledged: acknowledged)
    }
}
