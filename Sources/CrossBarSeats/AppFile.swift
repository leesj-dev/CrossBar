import CrossBarSystem
import Foundation

/// Other apps may keep their settings behind a link. Replace the file the app reads, leaving the link in place.
func replaceAppFile(_ data: Data, at url: URL, mode: Int? = nil, beforeRename: () throws -> Void = {}) throws {
    var entry = stat()
    let exists = lstat(url.path, &entry) == 0
    guard exists || errno == ENOENT else { throw CocoaError(.fileReadUnknown) }
    let linked = exists && entry.st_mode & S_IFMT == S_IFLNK
    let target = linked ? url.resolvingSymlinksInPath() : url
    var original = stat()
    if exists {
        guard lstat(target.path, &original) == 0, original.st_mode & S_IFMT == S_IFREG, original.st_uid == geteuid() else {
            throw CocoaError(.fileWriteNoPermission)
        }
    }
    let permissions = mode ?? (exists ? Int(original.st_mode & 0o777) : 0o600)
    try replaceAtomically(data, at: target, mode: permissions, flushed: true) {
        var current = stat()
        if exists {
            guard lstat(target.path, &current) == 0, current.st_dev == original.st_dev, current.st_ino == original.st_ino,
                  current.st_uid == original.st_uid, current.st_mode == original.st_mode,
                  stat(url.path, &current) == 0, current.st_dev == original.st_dev, current.st_ino == original.st_ino else {
                throw CocoaError(.fileWriteUnknown)
            }
        } else if lstat(url.path, &current) == 0 || errno != ENOENT {
            throw CocoaError(.fileWriteUnknown)
        }
        try beforeRename()
    }
}
