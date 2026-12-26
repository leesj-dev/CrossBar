import Foundation

/// An exclusive lock on a file, so one change runs at a time across every process. It is the file earlier
/// versions of CrossBar lock too, so an older copy that is still running excludes this one.
final class ChangeLock: Sendable {
    private let descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }

    /// Nil when someone else holds it. Two callers in one process exclude each other as well, because each
    /// opens the file for itself.
    static func acquire(_ url: URL) throws -> ChangeLock? {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw SeatError("CrossBar could not open its account change lock file.") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return nil
        }
        return ChangeLock(descriptor: descriptor)
    }

    /// Waits a moment for a save that is under way before giving up.
    static func acquire(_ url: URL, waiting: Duration) async throws -> ChangeLock? {
        let deadline = ContinuousClock.now + waiting
        while true {
            if let lock = try acquire(url) { return lock }
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return nil }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    deinit {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}
