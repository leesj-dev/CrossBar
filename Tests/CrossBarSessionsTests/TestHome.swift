import Foundation

/// A unique temporary folder that stands in for the home directory; tests never touch the real one.
final class TestHome {
    let url: URL

    init() {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CrossBarSessionsTests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func tearDown() {
        try? FileManager.default.removeItem(at: url)
    }
}
