import CrossBarSystem
import Foundation

/// The folders this Mac's server works with.
public struct ServerFolders: Sendable {
    /// Where the history is kept.
    public let dataFolder: URL

    public init(dataFolder: URL) {
        self.dataFolder = dataFolder
    }

    /// The folders of this copy of CrossBar. It stops a test that reaches it: a test must never open the real history.
    public static func live() -> ServerFolders {
        requireRealUse()
        return ServerFolders(
            dataFolder: dataFolder(bundleIdentifier: Bundle.main.bundleIdentifier ?? developmentBundleIdentifier))
    }

    /// The development and the released app each have a data folder of their own.
    public static func dataFolder(bundleIdentifier: String) -> URL {
        URL.applicationSupportDirectory
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
            .appendingPathComponent("Server", isDirectory: true)
    }

    /// The built phone page: in the app's resources, or in the checkout the program was built from.
    static func page(resources: URL?, program: URL?) -> URL? {
        var candidates: [URL] = []
        if let resources { candidates.append(resources.appendingPathComponent("Page", isDirectory: true)) }
        if var parent = program?.resolvingSymlinksInPath().deletingLastPathComponent() {
            while parent.path != "/" {
                candidates.append(parent.appendingPathComponent("web/dist", isDirectory: true))
                parent.deleteLastPathComponent()
            }
        }
        return candidates.first {
            var isFolder: ObjCBool = false
            return FileManager.default.fileExists(atPath: $0.path, isDirectory: &isFolder) && isFolder.boolValue
        }
    }
}

func requireRealUse() {
    precondition(NSClassFromString("XCTestCase") == nil, "Tests must not reach this Mac's real history or Tailscale.")
}
