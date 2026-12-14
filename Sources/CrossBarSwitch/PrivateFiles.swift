import Foundation

/// Writes `data` so that only the current user can read it: folder 0700, file 0600.
public func writePrivate(_ data: Data, to url: URL) throws {
    let folder = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(
        at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    // createDirectory leaves an existing folder alone, so tighten it explicitly.
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    try replaceAtomically(data, at: url, mode: 0o600)
}

/// Writes to a temporary file next to `url` and renames it into place, so readers never see a partial file.
public func replaceAtomically(_ data: Data, at url: URL, mode: Int) throws {
    let temp = url.deletingLastPathComponent()
        .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
    do {
        // Created with the final mode up front so the contents are never readable more widely.
        guard FileManager.default.createFile(
            atPath: temp.path, contents: data, attributes: [.posixPermissions: mode]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temp.path])
        }
        // The umask can strip bits at creation; set the exact mode.
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: temp.path)
        guard rename(temp.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    } catch {
        try? FileManager.default.removeItem(at: temp)
        throw error
    }
}
