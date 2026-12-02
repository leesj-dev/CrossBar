import Darwin
import Foundation

/// Process and open-file lookups the session catalog uses to tell which sessions are running.
public enum OpenFileProbe {
    /// `kill(pid, 0)` succeeds for a live process; EPERM means it exists but belongs to someone else.
    public static func isAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    /// Paths of Codex rollout files (`.jsonl` / `.jsonl.zst` under a `sessions` folder) that a process named exactly
    /// `codex` currently has open. Processes that cannot be inspected are skipped.
    public static func codexOpenPaths() -> Set<String> {
        var paths = Set<String>()
        for pid in allPIDs() where processName(pid) == "codex" {
            for path in vnodePaths(of: pid) where isRolloutPath(path) { paths.insert(path) }
        }
        return paths
    }

    private static func isRolloutPath(_ path: String) -> Bool {
        (path.hasSuffix(".jsonl") || path.hasSuffix(".jsonl.zst")) && path.split(separator: "/").contains("sessions")
    }

    private static func allPIDs() -> [pid_t] {
        // proc_listallpids returns a number of pids, not bytes, and its sizing call is unreliable, so grow until it fits.
        var capacity = 2048
        while capacity <= 1 << 20 {
            var pids = [pid_t](repeating: 0, count: capacity)
            let count = Int(pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) })
            if count <= 0 { return [] }
            if count < capacity { return pids.prefix(count).filter { $0 > 0 } }
            capacity *= 2
        }
        return []
    }

    private static func processName(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        let length = Int(proc_name(pid, &buffer, UInt32(buffer.count)))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func vnodePaths(of pid: pid_t) -> [String] {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let written = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard written > 0 else { return [] }
        var result: [String] = []
        for fd in fds.prefix(Int(written) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let got = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info,
                                     Int32(MemoryLayout<vnode_fdinfowithpath>.size))
            guard got == Int32(MemoryLayout<vnode_fdinfowithpath>.size) else { continue }
            let path = withUnsafeBytes(of: &info.pvip.vip_path) { raw in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            }
            if !path.isEmpty { result.append(path) }
        }
        return result
    }
}
