import CrossBarSessions
import Foundation
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

/// Codex sessions in a temporary folder.
struct CodexSessions {
    let home: URL
    private let fm = FileManager.default

    init(in testCase: XCTestCase) {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("CodexSessions-\(UUID().uuidString)", isDirectory: true)
        testCase.addTeardownBlock { [home] in try? FileManager.default.removeItem(at: home) }
    }

    /// Writes a session whose title is its id.
    func write(_ id: String, folder: String = "/work", at seconds: Int) throws {
        let day = home.appendingPathComponent("sessions/2026/12/28", isDirectory: true)
        try fm.createDirectory(at: day, withIntermediateDirectories: true)
        let file = day.appendingPathComponent("rollout-\(id).jsonl")
        try Data(#"{"type":"session_meta","payload":{"id":"\#(id)","cwd":"\#(folder)"}}"#.utf8).write(to: file)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: TimeInterval(seconds))], ofItemAtPath: file.path)
        let index = home.appendingPathComponent("session_index.jsonl")
        let known = (try? String(contentsOf: index, encoding: .utf8)) ?? ""
        try Data((known + #"{"id":"\#(id)","thread_name":"Title \#(id)"}"# + "\n").utf8).write(to: index)
    }

    @MainActor
    func list(pageSize: Int = 50, patience: Duration = .seconds(5)) -> SessionListStore {
        let nowhere = home.appendingPathComponent("nothing")
        let sources = SessionCatalogSources(desktopSessionsRoot: nowhere, claudeConfigDir: nowhere, codexHome: home)
        return SessionListStore(
            catalog: SessionCatalog(sources: sources, isProcessAlive: { _ in false }, openPaths: { [] }), pageSize: pageSize, patience: patience)
    }
}
