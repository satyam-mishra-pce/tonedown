import Darwin
import Foundation

/// Small lookups on running processes.
public enum ProcessTree {
    /// The parent of a process, or 0 if it can't be read.
    public static func parent(of pid: pid_t) -> pid_t {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return 0 }
        return pid_t(info.pbi_ppid)
    }

    /// Whether `pid` is one of `roots` or descends from one, within a few
    /// generations (browsers start their audio service as a child process).
    public static func descends(_ pid: pid_t, from roots: Set<pid_t>, generations: Int = 4) -> Bool {
        var current = pid
        for _ in 0...generations {
            if roots.contains(current) { return true }
            current = parent(of: current)
            if current <= 1 { return false }
        }
        return false
    }

    /// The executable of a process.
    public static func path(of pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard pid > 0, length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }

    /// The app bundle a process runs from: the innermost `.app` around its executable.
    public static func bundle(of pid: pid_t) -> Bundle? {
        guard let path = path(of: pid) else { return nil }
        var url = URL(fileURLWithPath: path)
        while url.path != "/" {
            if url.pathExtension == "app" { return Bundle(url: url) }
            url.deleteLastPathComponent()
        }
        return nil
    }

    /// The process at the other end of a connected Unix socket.
    public static func peer(of socket: Int32) -> pid_t? {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0, pid > 0 else { return nil }
        return pid
    }
}
