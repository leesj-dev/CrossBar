import Foundation

public enum HeldResolution: Sendable {
    /// `askedAt`, in milliseconds, is when the question came up: a session changed since then stays.
    case delete([String: [String]], askedAt: Double)
    case restore([String: [String]])
}

/// How a record is written differently from the copy it is written from.
struct RecordPatch: Equatable, Sendable {
    /// Nil keeps the copy's flag.
    var archived: Bool?
    /// Marked as completed.
    var acknowledges = false

    var isEmpty: Bool { self == RecordPatch() }

    func apply(to bytes: Data) throws -> Data {
        let flagged = try archived.map { try RecordJSON.withArchived(bytes, $0) } ?? bytes
        return acknowledges ? try RecordJSON.acknowledged(flagged) : flagged
    }
}

enum SyncAction: Equatable, Sendable {
    case create(folder: String, id: String, from: String, patch: RecordPatch)
    case overwrite(folder: String, id: String, from: String, patch: RecordPatch)
    case trash(folder: String, id: String)
    case hint(folder: String, ids: [String])

    var isHint: Bool {
        if case .hint = self { return true }
        return false
    }

    var folder: String {
        switch self {
        case .create(let folder, _, _, _), .overwrite(let folder, _, _, _), .trash(let folder, _), .hint(let folder, _): folder
        }
    }

    /// Whether a record of `folder` is archived once this action is done. Nil for the list of archived sessions,
    /// which changes no record.
    func archivedAfter(_ byKey: [String: SessionFolder]) -> (id: String, isArchived: Bool)? {
        switch self {
        case .create(_, let id, let from, let patch), .overwrite(_, let id, let from, let patch):
            (id, patch.archived ?? byKey[from]?.records[id]?.isArchived ?? false)
        case .trash(_, let id): (id, false)
        case .hint: nil
        }
    }
}

struct SyncPlan: Equatable, Sendable {
    var abort: String?
    var actions: [SyncAction] = []
    var deferred: [SyncAction] = []
    var tombstones: [String: Double] = [:]
    var held: [String: [String]] = [:]
    var notes: [String] = []
    var archived: [String] = []
}

enum SyncPlanner {
    /// More than this many sessions vanishing from one folder in one pass looks like a reset, not a user deleting.
    static let bulkLimit = 5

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
        // A session that came back needs no answer.
        for (key, ids) in held { held[key] = ids.filter { byKey[key]?.records[$0] == nil } }
        var vanished: [(key: String, ids: [String])] = []
        for key in state.known.keys.sorted() {
            let folder = byKey[key]
            let already = Set(held[key] ?? [])
            let ids = (state.known[key] ?? []).filter { id in
                !(folder.map { $0.records[id] != nil || $0.invalid[id] != nil } ?? false)
                    && tombstones[id] == nil && !already.contains(id)
            }
            if !ids.isEmpty { vanished.append((key, ids)) }
        }
        func hold(_ ids: [String], in key: String) { held[key] = ((held[key] ?? []) + ids).sorted() }
        func needsReview(_ key: String, _ ids: [String]) -> Bool {
            byKey[key] == nil || ids.count > bulkLimit || heldResolution != nil
        }
        // Before any deletion is decided, because a tombstone affects every folder.
        for (key, ids) in vanished where needsReview(key, ids) {
            hold(ids, in: key)
            notes.append("\(ids.count) sessions vanished from \(key) at once; held for review")
        }
        let asked = Set(held.values.joined())
        for (key, ids) in vanished where !needsReview(key, ids) {
            // The user is still being asked about some of them.
            let waiting = ids.filter(asked.contains)
            if !waiting.isEmpty { hold(waiting, in: key) }
            for id in ids where !asked.contains(id) { tombstones[id] = now }
        }

        switch heldResolution {
        case .restore(let shown):
            for (key, ids) in shown { held[key]?.removeAll(where: Set(ids).contains) }
        case .delete(let shown, let askedAt):
            var rest = held
            var resolved: Set<String> = []
            for (key, ids) in shown {
                let matches = Set(ids).intersection(held[key] ?? [])
                rest[key]?.removeAll(where: matches.contains)
                resolved.formUnion(matches)
            }
            // A tombstone affects every folder, so a session that still needs confirmation in one stays held in all.
            resolved.subtract(rest.values.joined())
            for id in resolved where tombstones[id] == nil { tombstones[id] = askedAt }
            held = held.mapValues { $0.filter { !resolved.contains($0) } }
        case nil: break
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
                if let after = action.archivedAfter(byKey) { flags[after.id] = after.isArchived }
            }
            let want = flags.filter(\.value).map(\.key).sorted()
            if want != f.hint.ids { hints.append(.hint(folder: f.key, ids: want)) }
        }
        return hints
    }

    /// Pure decision step: given what is on disk and what was remembered, say what to change.
    static func plan(folders unsorted: [SessionFolder], state: SyncState, protectedKeys: Set<String>,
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
            var patch = RecordPatch(archived: winner.copy.isArchived == isArchived ? nil : isArchived)
            // Marked completed, yet the record to be kept still says it waits.
            patch.acknowledges = winner.copy.waitingSince.map { (state.acknowledged?[id] ?? -.infinity) >= $0 } ?? false
            let desired: Digest256
            if patch.isEmpty {
                desired = winner.copy.digest256
            } else {
                do {
                    desired = Digest256.of(try patch.apply(to: winner.copy.loadBytes()))
                } catch is SessionRecord.ChangedSinceScan {
                    notes.append("\(id): changed while it was being read; left for the next pass")
                    continue
                } catch {
                    notes.append("\(id): archive flag could not be applied; left alone")
                    continue
                }
            }
            // Only after the winner's bytes could be patched: a skipped session stays out of the consensus.
            if isArchived { archived.append(id) }
            // The other folders are written from the winner's file as scanned, so its own rewrite comes last.
            var winnerRewrite: (action: SyncAction, protected: Bool)?
            for f in folders {
                let mine = f.records[id]
                if f.key == winner.key {
                    if mine?.digest256 != desired {
                        winnerRewrite = (.overwrite(folder: f.key, id: id, from: winner.key, patch: patch),
                                         protectedKeys.contains(f.key))
                    }
                    continue
                }
                if let reason = f.invalid[id] {
                    notes.append("\(f.key) has an unreadable copy of \(id) (\(reason)); left alone")
                    continue
                }
                if held[f.key]?.contains(id) == true { continue }
                if mine == nil {
                    actions.append(.create(folder: f.key, id: id, from: winner.key, patch: patch))
                } else if mine?.digest256 != desired {
                    push(.overwrite(folder: f.key, id: id, from: winner.key, patch: patch), protected: protectedKeys.contains(f.key))
                }
            }
            if let winnerRewrite { push(winnerRewrite.action, protected: winnerRewrite.protected) }
        }

        actions += hints(folders, byKey, after: actions, protectedKeys)

        return SyncPlan(abort: nil, actions: actions, deferred: deferred, tombstones: tombstones,
                        held: held, notes: notes, archived: archived)
    }
}
