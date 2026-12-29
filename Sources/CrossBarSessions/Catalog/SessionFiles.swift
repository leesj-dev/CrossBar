import Foundation

/// What each file yielded, by path, valid while the file is unchanged. The sync rewrites records under an old date.
final class FileCache<Parsed>: @unchecked Sendable {
    private struct Entry {
        var signature: SessionScanCache.Signature
        var parsed: Parsed?
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    /// `parse` throws when the file can't be read, which can work the next time, and returns nil when nothing is in it.
    func parsed(_ url: URL, parse: (URL) throws -> Parsed?) -> (record: Parsed?, didParse: Bool) {
        let path = url.path
        var st = stat()
        let signature = stat(path, &st) == 0 ? SessionScanCache.Signature(st) : nil
        if let kept = lock.withLock({ entries[path] }), kept.signature == signature { return (kept.parsed, false) }
        // Files are read by the thousand, and one can be hundreds of megabytes long.
        let parsed = Result { try autoreleasepool { try parse(url) } }
        guard let signature, case .success(let parsed) = parsed else {
            lock.withLock { entries[path] = nil }
            return (try? parsed.get(), true)
        }
        lock.withLock { entries[path] = Entry(signature: signature, parsed: parsed) }
        return (parsed, true)
    }

    /// Forgets the files that are gone.
    func keep(_ paths: some Sequence<String>) {
        let paths = Set(paths)
        lock.withLock { entries = entries.filter { paths.contains($0.key) } }
    }
}

/// What the readers of the tools have in common.
enum SessionFiles {
    static let untitled = "Untitled session"

    static func modificationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    /// The files in a folder, with their dates read along. None when it can't be read.
    static func contents(of folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    }

    /// Every file below a folder.
    static func tree(_ folder: URL) -> [URL] {
        FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])?
            .compactMap { $0 as? URL } ?? []
    }

    static func subdirectories(of url: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        return items.map { $0.resolvingSymlinksInPath() }.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
    }

    /// Hands over the lines until `body` throws `StopReading`.
    static func forEachLine(in url: URL, _ body: (Data) throws -> Void) throws {
        do { try LineReader.forEachLine(in: url, body) } catch is StopReading {}
    }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    static func object(_ json: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
    }

    static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    static func trimmed(_ value: String?) -> String? {
        nonEmpty(value?.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func firstLine(of text: String?) -> String? {
        trimmed(text)?.split(separator: "\n").first
            .flatMap { nonEmpty(String($0).trimmingCharacters(in: .whitespaces)) }
            .map { String($0.prefix(80)) }
    }
}

struct StopReading: Error {}
