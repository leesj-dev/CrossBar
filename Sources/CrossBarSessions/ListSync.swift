import Foundation

/// A JSON file each account folder keeps for itself, holding items that are merged one by one by their `id`.
struct SyncedList: Sendable {
    /// Path inside a session folder. Also the key of its memory in `state.json`.
    var path: String
    /// The arrays that hold the items; an item with a `host` goes into the last one.
    var arrays: [String]
    /// ISO 8601 UTC times that only move forward, so the latest one of any copy is kept.
    var latest: [String] = []
    /// A file that declares a newer format is left alone.
    var version: Int?

    static let all = [
        // Claude catches up a run it believes missed, so the run times have to travel with the task.
        SyncedList(path: "scheduled-tasks.json", arrays: ["scheduledTasks"],
                   latest: ["lastRunAt", "lastScheduledFor", "missedRunScanFloor"]),
        SyncedList(path: "backlog/tasks.json", arrays: ["items", "hostItems"], version: 1),
    ]
}

/// What a list held after the last pass.
public struct ListMemory: Codable, Equatable, Sendable {
    /// Item id to the agreed item, as JSON without its run times.
    public var items: [String: String]
    /// Folder key to item id to the digest of what that folder held.
    public var folders: [String: [String: String]]
    /// Ids removed by the user, which a folder that was not written yet may still hold.
    public var deleted: [String]

    public init(items: [String: String] = [:], folders: [String: [String: String]] = [:], deleted: [String] = []) {
        self.items = items; self.folders = folders; self.deleted = deleted
    }
}

/// Makes one list agree across the folders. A folder whose item differs from what it held last time is where
/// the user edited it; an item gone from a folder that held it was removed by the user.
enum ListSync {
    struct Outcome {
        var memory: ListMemory
        var written = 0
        var errors: [String] = []
    }

    private typealias Item = [String: Any]

    private struct File {
        var folder: SessionFolder
        var url: URL
        /// Nil when the folder has no such file yet.
        var root: [String: Any]?
        var mtime: Date = .distantPast
        var size = 0
        var items: [String: Item] = [:]
        var order: [String] = []
    }

    static func run(_ list: SyncedList, folders: [SessionFolder], memory: ListMemory, protectedKeys: Set<String>,
                    paths: SessionSyncPaths, stamp: String) -> Outcome {
        // A file that can't be understood is neither a source nor a target, and says nothing about removals.
        let files = folders.compactMap { read(list, $0) }
        var next = memory
        var deleted = Set(memory.deleted)

        var removed: Set<String> = []
        for file in files {
            let vanished = (memory.folders[file.folder.key] ?? [:]).keys.filter { file.items[$0] == nil }
            // Many at once looks like a reset file, not a user removing items: they are put back.
            if vanished.count <= SyncPlanner.bulkLimit { removed.formUnion(vanished) }
        }

        var agreed: [String: Item] = [:]
        for id in Set(files.flatMap { $0.items.keys }).union(memory.items.keys).sorted() {
            let copies = files.filter { $0.items[id] != nil }
            var added = false
            var changed: [File] = []
            for file in copies {
                guard let before = memory.folders[file.folder.key]?[id] else { added = true; continue }
                if before != digest(definition(list, file.items[id]!)) { changed.append(file) }
            }
            // Something new under a removed id is a new item; an untouched leftover is not.
            let isNew = added && (deleted.contains(id) || removed.contains(id))
            if (deleted.contains(id) || removed.contains(id)) && !isNew && changed.isEmpty {
                deleted.insert(id)
                continue
            }
            deleted.remove(id)

            let stored = memory.items[id].flatMap(object)
            let source = changed.max { $0.mtime < $1.mtime }?.items[id]
                ?? stored
                ?? copies.max { $0.mtime < $1.mtime }?.items[id]
            guard var item = source else { continue }
            // Moving a one-time task to a new time clears its run times. A copy still set to the old time must
            // not bring them back, or Claude takes the task as already run and never runs it.
            let sameRun = copies.filter { fireAt($0.items[id]) == fireAt(item) }
            for field in list.latest {
                let times = sameRun.compactMap { $0.items[id]?[field] as? String } + [item[field] as? String].compactMap { $0 }
                if let newest = times.max() { item[field] = newest }
            }
            // Run times stored only in memory would be lost, so they are kept with the agreed item.
            agreed[id] = item
        }

        var result = Outcome(memory: next)
        var held: [String: [String: String]] = memory.folders
        for var file in files {
            let key = file.folder.key
            let kept = file.order.filter { agreed[$0] != nil }
            let order = kept + agreed.keys.sorted().filter { file.items[$0] == nil }
            let differs = order != file.order
                || order.contains { !same(agreed[$0]!, file.items[$0]) }
            if differs, !protectedKeys.contains(key), file.root != nil || !agreed.isEmpty {
                do {
                    if try write(list, &file, order.map { agreed[$0]! }, paths: paths, stamp: stamp) {
                        file.items = agreed
                        result.written += 1
                    }
                } catch {
                    result.errors.append("\(list.path) \(key): \(error.localizedDescription)")
                }
            }
            held[key] = file.items.mapValues { digest(definition(list, $0)) }
        }
        next.folders = held
        next.items = agreed.compactMapValues(text)
        next.deleted = deleted.sorted()
        result.memory = next
        return result
    }

    private static func read(_ list: SyncedList, _ folder: SessionFolder) -> File? {
        let url = folder.dir.appendingPathComponent(list.path)
        var st = stat()
        if lstat(url.path, &st) != 0 { return errno == ENOENT ? File(folder: folder, url: url) : nil }
        guard st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1, Int(st.st_size) <= SessionScanner.maxRecordBytes,
              let data = try? Data(contentsOf: url),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if let version = list.version, (root["version"] as? Int) != version { return nil }
        var file = File(folder: folder, url: url, root: root, size: Int(st.st_size))
        file.mtime = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9)
        for name in list.arrays {
            guard let value = root[name] else { continue }
            guard let items = value as? [Item] else { return nil }
            for item in items {
                guard let id = item["id"] as? String else { return nil }
                if file.items[id] == nil { file.order.append(id) }
                file.items[id] = item
            }
        }
        return file
    }

    /// False when the app touched the file since it was read; the next pass sees the new content.
    private static func write(_ list: SyncedList, _ file: inout File, _ items: [Item], paths: SessionSyncPaths,
                              stamp: String) throws -> Bool {
        var root = file.root ?? (list.version.map { ["version": $0] } ?? [:])
        for (index, name) in list.arrays.enumerated() {
            let part = list.arrays.count == 1 ? items : items.filter { ($0["host"] != nil) == (index == list.arrays.count - 1) }
            root[name] = part
        }
        let data = try JSONSerialization.data(withJSONObject: root, options: [.withoutEscapingSlashes, .prettyPrinted])

        let manager = FileManager.default
        var st = stat()
        let exists = lstat(file.url.path, &st) == 0
        if exists != (file.root != nil) || (exists && Int(st.st_size) != file.size) { return false }
        if exists {
            let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
            if mtime != file.mtime.timeIntervalSince1970 { return false }
            // What is replaced is kept, so a wrong removal can be undone.
            let kept = paths.trashDir.appendingPathComponent(stamp).appendingPathComponent(file.folder.key)
                .appendingPathComponent(list.path)
            try manager.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.copyItem(at: file.url, to: kept)
        }
        try manager.createDirectory(at: file.url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        try writePrivateFile(data, to: file.url, staging: paths.stagingDir)
        return true
    }

    /// Staged in our own folder and renamed into place, so Claude never sees a partial file.
    private static func writePrivateFile(_ data: Data, to target: URL, staging: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = staging.appendingPathComponent("\(UUID().uuidString).tmp")
        guard manager.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if rename(temporary.path, target.path) != 0 {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            try? manager.removeItem(at: temporary)
            throw POSIXError(code)
        }
    }

    private static func fireAt(_ item: Item?) -> Double? { (item?["fireAt"] as? NSNumber)?.doubleValue }

    private static func definition(_ list: SyncedList, _ item: Item) -> String {
        text(item.filter { !list.latest.contains($0.key) }) ?? ""
    }

    private static func text(_ item: Item) -> String? {
        (try? JSONSerialization.data(withJSONObject: item, options: [.sortedKeys, .withoutEscapingSlashes]))
            .map { String(decoding: $0, as: UTF8.self) }
    }

    private static func object(_ text: String) -> Item? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? Item
    }

    private static func same(_ a: Item, _ b: Item?) -> Bool { b.map { text(a) == text($0) } ?? false }

    private static func digest(_ text: String) -> String {
        Digest256.of(Data(text.utf8)).data.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}
