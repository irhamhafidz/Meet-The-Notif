import Foundation
import IOKit.ps
import CoreMediaIO
import CoreAudio

/// Samples CPU, memory and battery for the "Mac" monitoring row.
final class SystemStats {
    struct Snapshot: Equatable {
        var cpu: Double = 0          // 0...1
        var memory: Double = 0       // 0...1
        var battery: Double? = nil   // 0...1, nil on desktops
        var charging = false
        var onAC = true              // running on the power adapter (false = on battery)
        var fullyCharged = false
        var minutesToFull: Int? = nil    // nil when macOS hasn't estimated it yet
        var minutesToEmpty: Int? = nil
        var cameraInUse = false
        var micInUse = false
    }

    private var prevTicks: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)?

    func sample() -> Snapshot {
        var s = Snapshot()
        s.cpu = cpuUsage()
        s.memory = memoryUsage()
        let battery = batteryInfo()
        s.battery = battery.level
        s.charging = battery.charging
        s.onAC = battery.onAC
        s.fullyCharged = battery.fullyCharged
        s.minutesToFull = battery.minutesToFull
        s.minutesToEmpty = battery.minutesToEmpty
        s.cameraInUse = cameraInUse()
        s.micInUse = micInUse()
        return s
    }

    /// True while any camera device is running (Meet, Zoom, FaceTime and browsers all show up here).
    private func cameraInUse() -> Bool {
        var devicesAddress = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
                                                       mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                                       mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var dataSize: UInt32 = 0
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        guard CMIOObjectGetPropertyDataSize(system, &devicesAddress, 0, nil, &dataSize) == 0, dataSize > 0 else {
            return false
        }
        var devices = [CMIODeviceID](repeating: 0, count: Int(dataSize) / MemoryLayout<CMIODeviceID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(system, &devicesAddress, 0, nil, dataSize, &used, &devices) == 0 else {
            return false
        }

        for device in devices {
            var runningAddress = CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
                                                           mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                                           mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
            var running: UInt32 = 0
            var runningUsed: UInt32 = 0
            let size = UInt32(MemoryLayout<UInt32>.size)
            if CMIOObjectGetPropertyData(device, &runningAddress, 0, nil, size, &runningUsed, &running) == 0,
               running != 0 {
                return true
            }
        }
        return false
    }

    /// True while another app is using the default microphone (its input device is running).
    private func micInUse() -> Bool {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                         &size, &deviceID) == noErr, deviceID != kAudioObjectUnknown
        else { return false }

        var running: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &running) == noErr else { return false }
        return running != 0
    }

    /// CPU usage since the previous sample (first call returns 0).
    private func cpuUsage() -> Double {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }

        let cur = (user: info.cpu_ticks.0, system: info.cpu_ticks.1,
                   idle: info.cpu_ticks.2, nice: info.cpu_ticks.3)
        defer { prevTicks = cur }
        guard let prev = prevTicks else { return 0 }

        let user = Double(cur.user &- prev.user)
        let system = Double(cur.system &- prev.system)
        let idle = Double(cur.idle &- prev.idle)
        let nice = Double(cur.nice &- prev.nice)
        let total = user + system + idle + nice
        return total > 0 ? (user + system + nice) / total : 0
    }

    /// "Used" = active + wired + compressed pages, as Activity Monitor roughly does.
    private func memoryUsage() -> Double {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }

        let page = Double(vm_kernel_page_size)
        let used = (Double(stats.active_count) + Double(stats.wire_count)
                    + Double(stats.compressor_page_count)) * page
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        return total > 0 ? min(1, used / total) : 0
    }

    private struct BatteryInfo {
        var level: Double? = nil
        var charging = false
        var onAC = true
        var fullyCharged = false
        var minutesToFull: Int? = nil
        var minutesToEmpty: Int? = nil
    }

    private func batteryInfo() -> BatteryInfo {
        var out = BatteryInfo()
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return out }

        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(info, source)?
                    .takeUnretainedValue() as? [String: Any],
                  let current = desc[kIOPSCurrentCapacityKey] as? Int,
                  let capacity = desc[kIOPSMaxCapacityKey] as? Int,
                  capacity > 0
            else { continue }
            out.level = Double(current) / Double(capacity)
            out.charging = (desc[kIOPSIsChargingKey] as? Bool) ?? false
            out.onAC = (desc[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            out.fullyCharged = (desc[kIOPSIsChargedKey] as? Bool) ?? false
            // macOS reports -1 (or nothing) while it is still working out an estimate.
            if let full = desc[kIOPSTimeToFullChargeKey] as? Int, full > 0 { out.minutesToFull = full }
            if let empty = desc[kIOPSTimeToEmptyKey] as? Int, empty > 0 { out.minutesToEmpty = empty }
            return out
        }
        return out
    }
}
