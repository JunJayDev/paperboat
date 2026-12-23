#if os(macOS)
import Darwin
import Foundation
import IOKit.ps

/// Reads how this Mac is doing (`MacStatus`). Only reads: battery, load,
/// memory pressure, the startup disk's space, uptime, temperature.
public enum MacStatusReader {
    private static let lock = NSLock()
    /// The processors' counters at the last reading, for the load since.
    private static var last: (ticks: CPUTicks, time: Double)?
    private static let host = mach_host_self()

    /// Takes a moment the first time, to measure the load over a short while.
    public static func read() -> MacStatus {
        MacStatus(battery: battery(), cpu: cpuLoad(), memory: MacStatus.Level(memoryPressure: sysctlInt("kern.memorystatus_vm_pressure_level") ?? 1),
                  disk: disk(), uptime: uptime(), thermal: MacStatus.Level(thermalState: ProcessInfo.processInfo.thermalState.rawValue))
    }

    static func battery() -> MacStatus.Battery? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any] else { continue }
            if let battery = MacStatus.Battery(powerSource: description) { return battery }
        }
        return nil
    }

    static func ticks() -> CPUTicks? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count) }
        }
        guard result == KERN_SUCCESS else { return nil }
        let t = info.cpu_ticks
        return CPUTicks(user: t.0, system: t.1, idle: t.2, nice: t.3)
    }

    /// The load since the last reading; after none for a while, over a
    /// quarter of a second now.
    static func cpuLoad() -> Double {
        guard var now = ticks() else { return 0 }
        var time = ProcessInfo.processInfo.systemUptime
        let earlier: CPUTicks
        if let last = lock.withLock({ last }), time - last.time < 30, time - last.time > 0.2 {
            earlier = last.ticks
        } else {
            earlier = now
            Thread.sleep(forTimeInterval: 0.25)
            now = ticks() ?? now
            time = ProcessInfo.processInfo.systemUptime
        }
        lock.withLock { last = (now, time) }
        return CPUTicks.load(from: earlier, to: now)
    }

    static func disk() -> MacStatus.Disk? {
        let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                                              .volumeTotalCapacityKey])
        guard let free = values?.volumeAvailableCapacityForImportantUsage, let total = values?.volumeTotalCapacity else { return nil }
        return MacStatus.Disk(free: free, total: Int64(total))
    }

    /// Since startup, sleep included, as `uptime` counts it.
    static func uptime() -> Double {
        var boot = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0, boot.tv_sec > 0 else {
            return ProcessInfo.processInfo.systemUptime
        }
        return max(0, Date().timeIntervalSince1970 - (Double(boot.tv_sec) + Double(boot.tv_usec) / 1_000_000))
    }

    private static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }
}
#endif
