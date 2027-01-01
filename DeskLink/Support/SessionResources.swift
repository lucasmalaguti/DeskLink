import Darwin
import Foundation

/// Reads only this process, without recording input, frames or other apps.
struct ProcessMemorySnapshot {
    let footprintMiB: Double
    let residentMiB: Double

    static func current() -> ProcessMemorySnapshot? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return ProcessMemorySnapshot(footprintMiB: Double(info.phys_footprint) / 1_048_576,
                                     residentMiB: Double(info.resident_size) / 1_048_576)
    }
}

/// Called by the session's timer on main. No extra timer and no
/// sample history: retain only the baseline, most recent deadline and peak.
final class SessionResources {
    private var role: String?
    private var started: TimeInterval = 0
    private var nextSample: TimeInterval = 0
    private var baseline: Double?
    private var peak: Double = 0

    func start(role: String) {
        self.role = role
        started = ProcessInfo.processInfo.systemUptime
        nextSample = 0
        baseline = nil
        peak = 0
        sampleIfDue()
    }

    func sampleIfDue(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let role, now >= nextSample else { return }
        nextSample = now + 60
        guard let memory = ProcessMemorySnapshot.current() else { return }
        if baseline == nil { baseline = memory.footprintMiB }
        peak = max(peak, memory.footprintMiB)
        DeskLinkLogger.shared.info(String(format:
            "DeskLink memory [%@]: footprint=%.1f MiB; resident=%.1f MiB; delta=%.1f MiB; peak=%.1f MiB; session=%.0f min.",
            role, memory.footprintMiB, memory.residentMiB, memory.footprintMiB - (baseline ?? 0),
            peak, max(0, now - started) / 60))
    }

    func stop() {
        guard role != nil else { return }
        nextSample = 0
        sampleIfDue()
        role = nil
    }
}
