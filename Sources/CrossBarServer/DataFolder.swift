import Foundation

/// A system call that failed, as the log may show it.
struct FileError: Error, Equatable, CustomStringConvertible {
    let code: Int32
    init(_ code: Int32 = errno) { self.code = code }
    var description: String { String(cString: strerror(code)) }
}

/// The private folder of the history.
enum DataFolder {
    /// Makes the folder and lets only this user in. A symbolic link could lead anywhere, so it is refused.
    static func prepare(_ folder: URL) throws(FileError) {
        // Without the slash at the end, which would look through a link.
        var path = folder.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        do {
            try FileManager.default.createDirectory(
                atPath: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw FileError((((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)?.code).map(Int32.init) ?? EIO)
        }
        var info = stat()
        guard lstat(path, &info) == 0 else { throw FileError() }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw FileError(ENOTDIR) }
        guard chmod(path, 0o700) == 0 else { throw FileError() }
    }

    /// Opens or makes a file that only this user can read, and returns its descriptor.
    static func openPrivate(_ file: URL) throws(FileError) -> Int32 {
        let descriptor = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw FileError() }
        guard fchmod(descriptor, 0o600) == 0 else {
            let error = FileError()
            close(descriptor)
            throw error
        }
        return descriptor
    }

    /// Takes the folder for this server. Nil while another one has it, also one of an earlier version. Closing the
    /// descriptor gives it back.
    static func lock(_ folder: URL) throws(FileError) -> Int32? {
        let descriptor = try openPrivate(folder.appendingPathComponent("lock"))
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return descriptor }
        let error = FileError()
        close(descriptor)
        guard error.code == EWOULDBLOCK else { throw error }
        return nil
    }
}
