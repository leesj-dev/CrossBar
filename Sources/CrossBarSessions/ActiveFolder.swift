
import Darwin
import Foundation

public enum ActiveFolder {
    /// Claude runs on one of two data folders, or on both when two copies run, and locks the ones it uses. In the
    /// subscription folder only the open account is protected. Every account of the API folder is, because
    /// nothing outside its log names the open one. When Claude runs but holds neither lock, as while it starts,
    /// both count as in use.
    static func protectedKeys(running: Bool, paths: SessionSyncPaths, folderKeys: [String]) -> Set<String> {
        guard running else { return [] }
        let apiKeys = folderKeys.filter { $0.hasPrefix(SessionSyncPaths.apiKeyPrefix) }
        let open = protectedKeys(
            running: true, active: ClaudeLog.currentIdentity(log: paths.mainLog),
            signedInAccount: paths.appConfig.flatMap { ClaudeLog.signedInAccount(config: $0) },
            folderKeys: folderKeys.filter { !$0.hasPrefix(SessionSyncPaths.apiKeyPrefix) })
        guard let apiRoot = paths.apiSessionsRoot, !apiKeys.isEmpty else { return open }
        switch (isInUse(dataFolder(of: paths.sessionsRoot)), isInUse(dataFolder(of: apiRoot))) {
        case (true, false): return open
        case (false, true): return Set(apiKeys)
        default: return open.union(apiKeys)
        }
    }

    private static func dataFolder(of sessionsRoot: URL) -> URL { sessionsRoot.deletingLastPathComponent() }

    /// Claude locks the first file when it starts, and its web view the second.
    static let lockFiles = ["running-app.lock", "Local Storage/leveldb/LOCK"]

    /// Only asks who holds the locks. Taking one, even for a moment, could keep Claude from starting.
    static func isInUse(_ dataFolder: URL) -> Bool {
        lockFiles.contains { name in
            let descriptor = open(dataFolder.appendingPathComponent(name).path, O_RDONLY | O_CLOEXEC)
            guard descriptor >= 0 else { return false }
            defer { close(descriptor) }
            var lock = flock()
            lock.l_type = Int16(F_WRLCK)
            lock.l_whence = Int16(SEEK_SET)
            return fcntl(descriptor, F_GETLK, &lock) == 0 && lock.l_type != Int16(F_UNLCK)
        }
    }

    /// The folder Claude holds in memory must not have records overwritten or removed while it runs.
    ///
    /// `active` comes from the log, which a cleaning tool can delete while Claude keeps writing to the
    /// unlinked file, so no line names a folder until Claude restarts. `signedInAccount`, the account in
    /// Claude's settings file, then stands in: it protects every organization of that account and lets the
    /// other accounts catch up. When the two name different accounts, as while a sign-in is loading, both
    /// are protected. When neither names a folder, every folder is protected.
    public static func protectedKeys(running: Bool, active: ClaudeIdentity?, signedInAccount: String? = nil,
                                     folderKeys: [String]) -> Set<String> {
        guard running else { return [] }
        if let active, signedInAccount == nil || signedInAccount == active.account { return [active.folderKey] }
        guard let signedInAccount else { return Set(folderKeys) }
        let signedIn = Set(folderKeys.filter { $0.hasPrefix(signedInAccount + "/") })
        if let active { return signedIn.union([active.folderKey]) }
        return signedIn.isEmpty ? Set(folderKeys) : signedIn
    }
}
