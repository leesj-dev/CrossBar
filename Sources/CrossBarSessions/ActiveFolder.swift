
public enum ActiveFolder {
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
