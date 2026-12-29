import Darwin
import Foundation

/// Samples the current process's resource usage using Darwin / Mach APIs, and includes the
/// helper processes that do work on its behalf (child processes and VideoToolbox XPC helpers).
enum ResourceSampler {
    struct Snapshot: Sendable {
        let cpuSeconds: TimeInterval
        let memoryBytes: UInt64
        let helperNames: [String]
    }

    static func snapshot() -> Snapshot {
        var cpuSeconds = processCPUTime()
        var memoryBytes = memoryUsage()
        let helpers = relatedHelperProcesses()
        let timebase = machTimebase()

        for helper in helpers {
            var info = rusage_info_current()
            let status = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rebound in
                    proc_pid_rusage(helper.pid, RUSAGE_INFO_CURRENT, rebound)
                }
            }
            guard status == 0 else { continue }
            // rusage_info CPU times are in Mach absolute-time ticks on Apple silicon.
            cpuSeconds += Double(info.ri_user_time + info.ri_system_time)
                * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
            memoryBytes += UInt64(info.ri_phys_footprint)
        }

        let names = Array(Set(helpers.map(\.name))).sorted()
        return Snapshot(cpuSeconds: cpuSeconds, memoryBytes: memoryBytes, helperNames: names)
    }

    /// Total user + system CPU time consumed by this process so far.
    static func processCPUTime() -> TimeInterval {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
        let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
        return user + system
    }

    /// Physical memory footprint of this process in bytes.
    static func memoryUsage() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride
        )
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return UInt64(info.phys_footprint)
    }

    // MARK: - Related helper processes

    private struct RelatedProcess {
        let pid: pid_t
        let name: String
    }

    private static let videoToolboxHelperPrefixes = [
        "VTDecoderXPCService",
        "VTEncoderXPCService",
    ]

    /// Child processes of SwiftNVR plus the VideoToolbox decoder/encoder XPC helpers started
    /// for this app. Shared system daemons (aned, WindowServer, mediaanalysisd, etc.) are not
    /// attributed because they serve every process on the Mac.
    private static func relatedHelperProcesses() -> [RelatedProcess] {
        let ourPID = getpid()
        var ourStart = Date().timeIntervalSince1970
        var ourInfo = proc_bsdinfo()
        if withUnsafeMutablePointer(to: &ourInfo, { pointer in
            proc_pidinfo(ourPID, PROC_PIDTBSDINFO, 0, pointer, Int32(MemoryLayout<proc_bsdinfo>.size))
        }) == Int32(MemoryLayout<proc_bsdinfo>.size) {
            ourStart = Double(ourInfo.pbi_start_tvsec) + Double(ourInfo.pbi_start_tvusec) / 1_000_000
        }

        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 64)
        let filled = pids.withUnsafeMutableBufferPointer { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count * MemoryLayout<pid_t>.size))
        }
        guard filled > 0 else { return [] }

        var infoByPID: [pid_t: proc_bsdinfo] = [:]
        var childrenByParent: [pid_t: [pid_t]] = [:]
        for pid in pids.prefix(Int(filled)) where pid > 0 {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, pointer, size)
            }
            guard result == size else { continue }
            infoByPID[pid] = info
            childrenByParent[pid_t(bitPattern: info.pbi_ppid), default: []].append(pid)
        }

        var relatedPIDs = Set<pid_t>()
        var queue = childrenByParent[ourPID] ?? []
        while let child = queue.popLast() {
            guard relatedPIDs.insert(child).inserted else { continue }
            queue.append(contentsOf: childrenByParent[child] ?? [])
        }

        let uid = getuid()
        for (pid, info) in infoByPID where pid != ourPID && !relatedPIDs.contains(pid) {
            guard info.pbi_uid == uid else { continue }
            let start = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
            // VideoToolbox spawns its XPC helper when this app first uses it; helpers older than
            // SwiftNVR belong to other apps.
            guard start >= ourStart - 1.0 else { continue }
            let path = processPath(pid)
            let name = URL(fileURLWithPath: path).lastPathComponent
            if videoToolboxHelperPrefixes.contains(where: { name.hasPrefix($0) }) {
                relatedPIDs.insert(pid)
            }
        }

        return relatedPIDs.map { pid in
            let name = processPath(pid).split(separator: "/").last.map(String.init) ?? "helper"
            return RelatedProcess(pid: pid, name: name)
        }
    }

    private static func processPath(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return "" }
        return String(cString: buffer)
    }

    private static func machTimebase() -> mach_timebase_info_data_t {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return timebase
    }
}
