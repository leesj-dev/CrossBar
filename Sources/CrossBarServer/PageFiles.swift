import CryptoKit
import Foundation

/// The files of the phone page, which `web/` builds.
struct PageFiles: Sendable {
    struct File: Sendable {
        /// Where it is served.
        var path: String
        var kind: String
        var content: Data
        /// A digest of the content in quotes, as `ETag` has it.
        var etag: String

        init(path: String, kind: String, content: Data) {
            self.path = path
            self.kind = kind
            self.content = content
            etag = "\"\(Secret.hex(Data(SHA256.hash(data: content))).prefix(16))\""
        }
    }

    private static let list = [
        ("/", "index.html", "text/html; charset=utf-8"),
        ("/app.js", "app.js", "text/javascript; charset=utf-8"),
        ("/app.css", "app.css", "text/css; charset=utf-8"),
        ("/manifest.json", "manifest.json", "application/json"),
        ("/licenses.txt", "licenses.txt", "text/plain; charset=utf-8"),
        ("/icons/agentsmeter-180.png", "icons/agentsmeter-180.png", "image/png"),
        ("/icons/agentsmeter-192.png", "icons/agentsmeter-192.png", "image/png"),
        ("/icons/agentsmeter-512.png", "icons/agentsmeter-512.png", "image/png")
    ]

    private(set) var files: [File]

    subscript(path: String) -> File? { files.first { $0.path == path } }

    /// Nil unless every file is there.
    init?(folder: URL) {
        files = []
        for (path, name, kind) in Self.list {
            guard let content = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return nil }
            files.append(File(path: path, kind: kind, content: content))
        }
    }

    private init(files: [File]) { self.files = files }

    /// Stands in for the page in tests, which need no Node.js.
    static let placeholder = PageFiles(files: list.map { path, name, kind in
        File(path: path, kind: kind, content: Data("placeholder for \(name)\n".utf8))
    })
}
