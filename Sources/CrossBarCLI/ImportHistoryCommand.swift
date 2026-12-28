import CrossBarLink
import CrossBarServer
import Foundation

/// `crossbar import-history`: adds the history of another program to CrossBar's.
enum ImportHistoryCommand {
    /// Into the history of the app this tool belongs to, so the released and the development copy each get their own.
    static func run(from: String, accounts: String, dryRun: Bool, app: AppBundleLocator) throws -> String {
        try HistoryImport.run(
            dataFolder: ServerFolders.dataFolder(bundleIdentifier: app.bundleIdentifier),
            from: URL(fileURLWithPath: from), accounts: URL(fileURLWithPath: accounts), dryRun: dryRun)
    }
}
