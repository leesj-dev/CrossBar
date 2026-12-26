import Darwin
import Foundation

/// One process of this user.
struct RunningProcess: Equatable, Sendable {
    var pid: Int32
    var parent: Int32
    var started: Date?
    /// The file that runs, with links resolved.
    var executable: String
    /// What the program was started with, its own name first. Nil when it can't be read.
    var arguments: [String]?

    /// The name the program was started by, and the name of the file that runs. They differ when a command is
    /// a link, as with Homebrew.
    var names: Set<String> {
        Set([arguments?.first, executable].compactMap { $0 }.map { ($0 as NSString).lastPathComponent })
    }
}

/// The running processes of this user. A change that can't see them is refused, so a failure is thrown
/// rather than reported as none.
protocol ProcessList: Sendable {
    func all() throws -> [RunningProcess]
}

struct ProcessTable {
    let byPID: [Int32: RunningProcess]

    init(_ processes: [RunningProcess]) {
        byPID = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
    }

    subscript(pid: Int32) -> RunningProcess? { byPID[pid] }

    /// The parents of a process, nearest first.
    func ancestors(of process: RunningProcess) -> [RunningProcess] {
        var result: [RunningProcess] = []
        var seen: Set<Int32> = [process.pid]
        var next = byPID[process.parent]
        while let parent = next, seen.insert(parent.pid).inserted {
            result.append(parent)
            next = byPID[parent.parent]
        }
        return result
    }

    /// Whether an app with this bundle name started the process, directly or through another one.
    func isStarted(_ process: RunningProcess, by bundleNames: [String]) -> Bool {
        ancestors(of: process).contains { $0.isInside(bundleNames) }
    }
}

extension RunningProcess {
    /// Whether the file that runs is inside an app with one of these names. Upper and lower case count: the
    /// Claude app runs its sessions from a folder of its own that is named `claude.app`.
    func isInside(_ bundleNames: [String]) -> Bool {
        bundleNames.contains { executable.contains("/\($0)/Contents/") }
    }
}

struct LiveProcessList: ProcessList {
    func all() throws -> [RunningProcess] {
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())]
        var size = 0
        guard sysctl(&name, UInt32(name.count), nil, &size, nil, 0) == 0, size > 0 else { throw Self.unreadable }
        // Processes can start between the two calls.
        size += 64 * MemoryLayout<kinfo_proc>.stride
        var table = [kinfo_proc](repeating: kinfo_proc(), count: size / MemoryLayout<kinfo_proc>.stride)
        guard sysctl(&name, UInt32(name.count), &table, &size, nil, 0) == 0, size > 0 else { throw Self.unreadable }

        var limit: Int32 = 0
        var limitSize = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.argmax", &limit, &limitSize, nil, 0) == 0, limit > 0 else { throw Self.unreadable }
        var buffer = [UInt8](repeating: 0, count: Int(limit))

        return table.prefix(size / MemoryLayout<kinfo_proc>.stride).compactMap { entry in
            // An exited process that its parent hasn't collected yet does nothing any more.
            guard entry.kp_proc.p_pid > 0, Int32(entry.kp_proc.p_stat) != SZOMB else { return nil }
            let pid = entry.kp_proc.p_pid
            let start = entry.kp_proc.p_un.__p_starttime
            return RunningProcess(
                pid: pid, parent: entry.kp_eproc.e_ppid,
                started: Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1e6),
                executable: Self.path(of: pid), arguments: Self.arguments(of: pid, buffer: &buffer))
        }
    }

    private static let unreadable = SeatError("CrossBar could not read the list of running programs.")

    private static func path(of pid: Int32) -> String {
        // PROC_PIDPATHINFO_MAXSIZE, which Swift doesn't import.
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &path, UInt32(path.count))
        return length > 0 ? String(decoding: path.prefix(Int(length)), as: UTF8.self) : ""
    }

    private static func arguments(of pid: Int32, buffer: inout [UInt8]) -> [String]? {
        var name: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = buffer.count
        guard sysctl(&name, UInt32(name.count), &buffer, &size, nil, 0) == 0 else { return nil }
        return parse(buffer.prefix(size))
    }

    /// The kernel gives a count, the path, padding, and then the arguments followed by the environment, each
    /// ended by a zero byte. Only the counted arguments are read: the environment can hold secrets.
    static func parse(_ bytes: ArraySlice<UInt8>) -> [String]? {
        guard bytes.count > 4 else { return nil }
        let count = bytes.prefix(4).enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
        var rest = bytes.dropFirst(4)
        rest = rest.drop { $0 != 0 }.drop { $0 == 0 }
        var arguments: [String] = []
        while arguments.count < count, !rest.isEmpty {
            let argument = rest.prefix { $0 != 0 }
            arguments.append(String(decoding: argument, as: UTF8.self))
            rest = rest.dropFirst(argument.count + 1)
        }
        return arguments.count == count ? arguments : nil
    }
}

/// Sees nothing, for a controller that must not look at this Mac.
struct NoProcesses: ProcessList {
    func all() -> [RunningProcess] { [] }
}
