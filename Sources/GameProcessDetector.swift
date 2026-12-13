import Foundation
import AppKit
import Darwin

/// Identify the executable owned by a live PID, never a path in its arguments.
/// WoW can spend several minutes starting without a window or Workspace entry.
enum GameProcessDetector {
    struct Snapshot {
        let pid: pid_t
        let executablePath: String
        let status: UInt32
    }

    static func isGame(_ process: Snapshot) -> Bool {
        guard process.pid > 0, process.status != 0, process.status != UInt32(SZOMB),
              process.executablePath.hasPrefix("/"), !process.executablePath.contains("\0") else { return false }
        let executable = URL(fileURLWithPath: process.executablePath).standardizedFileURL
        let macOS = executable.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        return executable.lastPathComponent == "World of Warcraft"
            && macOS.lastPathComponent == "MacOS"
            && contents.lastPathComponent == "Contents"
            && contents.deletingLastPathComponent().pathExtension == "app"
    }

    static func matchingPIDs(_ candidates: [pid_t],
                             inspect: (pid_t) -> Snapshot? = snapshot) -> [pid_t] {
        Set(candidates).filter { pid in
            guard pid > 0, let process = inspect(pid), process.pid == pid else { return false }
            return isGame(process)
        }.sorted()
    }

    static func runningPIDs() -> [pid_t] {
        // Workspace supplies known application PIDs if the process-list API is
        // temporarily unavailable. Its cached name/bundle URL is not evidence
        // that a game executable is still running.
        let applications = NSWorkspace.shared.runningApplications
            .filter { !$0.isTerminated }
            .map(\.processIdentifier)
        return matchingPIDs(allPIDs() + applications)
    }

    static func snapshot(_ pid: pid_t) -> Snapshot? {
        guard pid > 0 else { return nil }
        var before = proc_bsdinfo()
        let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &before, infoSize) == infoSize,
              before.pbi_pid == UInt32(pid), before.pbi_status != UInt32(SZOMB) else { return nil }
        // PROC_PIDPATHINFO_MAXSIZE is a C expression macro (4 * MAXPATHLEN)
        // that Swift does not import directly.
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = path.withUnsafeMutableBytes { buffer in
            proc_pidpath(pid, buffer.baseAddress, UInt32(buffer.count))
        }
        guard length > 0 else { return nil }
        var after = proc_bsdinfo()
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &after, infoSize) == infoSize,
              after.pbi_pid == before.pbi_pid,
              after.pbi_start_tvsec == before.pbi_start_tvsec,
              after.pbi_start_tvusec == before.pbi_start_tvusec else { return nil }
        return Snapshot(pid: pid, executablePath: String(cString: path), status: after.pbi_status)
    }

    private static func allPIDs() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var capacity = min(Int(count) + 128, 1_048_576)
        // Retry a growing process list once, with bounded allocation.
        for attempt in 0..<2 {
            var pids = [pid_t](repeating: 0, count: capacity)
            let found = pids.withUnsafeMutableBytes { buffer in
                proc_listallpids(buffer.baseAddress, Int32(buffer.count))
            }
            guard found > 0 else { return [] }
            if Int(found) < capacity || capacity == 1_048_576 || attempt == 1 {
                return Array(pids.prefix(min(Int(found), capacity)))
            }
            capacity = min(capacity * 2, 1_048_576)
        }
        return []
    }
}
