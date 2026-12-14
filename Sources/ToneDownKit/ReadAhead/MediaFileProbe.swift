import Darwin
import Foundation

/// Finds the video and audio files a player has open.
///
/// A player keeps the file it is playing open for reading, and macOS lets a
/// process list the open files of other processes of the same user. That is
/// all ToneDown needs to listen to a local file ahead of its player, with no
/// help from the player and no extra permission.
public enum MediaFileProbe {
    /// Extensions worth a look. Whether the audio can actually be read is
    /// decided when the file is opened.
    public static let extensions: Set<String> = [
        "mp4", "m4v", "mov", "m4a", "m4b", "mp3", "wav", "aif", "aiff", "caf", "flac", "aac", "ac3", "eac3",
        "mkv", "mka", "webm", "avi", "ts", "mts", "m2ts", "mpg", "mpeg", "3gp", "ogg", "opus",
    ]

    /// Paths that hold an app's own sounds or system media, not what the user is watching.
    static func isUninteresting(_ path: String) -> Bool {
        path.hasPrefix("/System/") || path.hasPrefix("/usr/") || path.hasPrefix("/Library/")
            || path.contains(".app/") || path.contains(".framework/") || path.contains("/Library/Sounds/")
            || path.contains(".photoslibrary/")
    }

    /// Media files `pid` has open, by path. Empty if the process can't be
    /// inspected (another user's, or gone).
    public static func openMediaFiles(of pid: pid_t) -> [URL] {
        guard pid > 0 else { return [] }
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        // Room for descriptors opened between the two calls.
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
        let used = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard used > 0 else { return [] }
        var seen = Set<String>()
        var result: [URL] = []
        for fd in fds.prefix(Int(used) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let infoSize = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, infoSize) == infoSize else { continue }
            // Regular files only.
            guard info.pfi.fi_type == UInt32(PROX_FDTYPE_VNODE), (info.pvip.vip_vi.vi_stat.vst_mode & S_IFMT) == S_IFREG else { continue }
            let path = withUnsafePointer(to: &info.pvip.vip_path) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            guard !path.isEmpty, !seen.contains(path) else { continue }
            let url = URL(fileURLWithPath: path)
            guard extensions.contains(url.pathExtension.lowercased()), !isUninteresting(path) else { continue }
            seen.insert(path)
            result.append(url)
        }
        return result
    }

    /// Media files open in any of `pids` or the processes that started them
    /// (a player may hand playback to a helper), without duplicates.
    public static func openMediaFiles(ofAny pids: some Sequence<pid_t>) -> [URL] {
        var checked = Set<pid_t>()
        var seen = Set<String>()
        var result: [URL] = []
        for root in pids {
            var pid = root
            for _ in 0..<3 {
                guard pid > 1, checked.insert(pid).inserted else { break }
                for url in openMediaFiles(of: pid) where seen.insert(url.path).inserted { result.append(url) }
                pid = ProcessTree.parent(of: pid)
            }
        }
        return result
    }
}
