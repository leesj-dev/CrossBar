
public enum ActiveFolder {
    /// The folder Claude holds in memory must not have records overwritten or removed while it runs.
    /// When Claude runs but the active folder is unknown, every folder is protected.
    public static func protectedKeys(running: Bool, active: ClaudeIdentity?, folderKeys: [String]) -> Set<String> {
        guard running else { return [] }
        guard let active else { return Set(folderKeys) }
        return [active.folderKey]
    }
}
