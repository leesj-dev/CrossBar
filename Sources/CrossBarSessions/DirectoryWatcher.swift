import CoreServices
import Foundation

/// Calls `onChange` (coalesced by `latency`) whenever anything under `url` changes, however deep.
/// A missing folder is simply not watched; the periodic pass covers that case.
public final class DirectoryWatcher: @unchecked Sendable {
    private let url: URL
    private let latency: TimeInterval
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "io.github.leesj-dev.crossbar.directory-watcher")
    private let queueKey = DispatchSpecificKey<Void>()

    private let lock = NSLock()
    private var stream: FSEventStreamRef?   // guarded by lock
    private var stopped = true              // guarded by lock

    public init(url: URL, latency: TimeInterval = 1.0, onChange: @escaping @Sendable () -> Void) {
        self.url = url; self.latency = latency; self.onChange = onChange
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit { stop() }

    public func start() {
        lock.lock(); defer { lock.unlock() }
        guard stream == nil, FileManager.default.fileExists(atPath: url.path) else { return }

        // The stream keeps the watcher alive until it is released, so a late callback never sees a freed object.
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<DirectoryWatcher>.fromOpaque(info).retain()
                return UnsafeRawPointer(info)
            },
            release: { info in
                guard let info else { return }
                Unmanaged<DirectoryWatcher>.fromOpaque(info).release()
            },
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<DirectoryWatcher>.fromOpaque(info).takeUnretainedValue().fire()
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let created = FSEventStreamCreate(
            nil, callback, &context, [url.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags) else { return }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            return
        }
        stream = created
        stopped = false
    }

    /// Safe from any thread. When it returns, no `onChange` is running and none will start.
    public func stop() {
        lock.lock()
        stopped = true
        let current = stream
        stream = nil
        lock.unlock()
        guard let current else { return }
        FSEventStreamStop(current)
        FSEventStreamInvalidate(current)
        FSEventStreamRelease(current)
        // Wait for a callback that was already running, unless stop() was called from onChange itself.
        if DispatchQueue.getSpecific(key: queueKey) == nil { queue.sync {} }
    }

    private func fire() {
        lock.lock()
        let live = !stopped
        lock.unlock()
        if live { onChange() }
    }
}
