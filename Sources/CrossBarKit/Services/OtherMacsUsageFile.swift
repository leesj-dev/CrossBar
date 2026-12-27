import CrossBarFiles
import CrossBarLink
import Foundation

/// Keeps what the other Macs used, so the totals of a connected Mac stay complete while it can't reach the main Mac.
struct OtherMacsUsageFile: Sendable {
    struct Content: Codable, Equatable {
        /// The main Mac that told it.
        var main: String
        var names: [String: String]
        var usage: OtherMacsUsage
    }

    let url: URL
    /// Writes one after the other, off the main thread.
    private let queue = DispatchQueue(label: "crossbar.other-macs-usage", qos: .utility)

    init(url: URL) { self.url = url }

    func read(main: String) -> Content? {
        guard let data = try? Data(contentsOf: url), let content = try? JSONDecoder().decode(Content.self, from: data),
              content.main == main else { return nil }
        return content
    }

    func write(_ content: Content) {
        queue.async { [url] in
            guard let data = try? JSONEncoder().encode(content) else { return }
            try? writePrivate(data, to: url)
        }
    }

    func remove() {
        queue.async { [url] in try? FileManager.default.removeItem(at: url) }
    }

    /// Returns once everything before is written.
    func finish() { queue.sync {} }
}
