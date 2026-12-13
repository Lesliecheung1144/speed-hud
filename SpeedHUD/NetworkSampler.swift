import Foundation

/// Reads cumulative byte counters for the primary Wi-Fi (en0) and cellular
/// (pdp_ip0) interfaces via getifaddrs, and turns successive readings into
/// per-second up/down rates. Auxiliary en*/pdp_ip* interfaces and VPN
/// tunnels (utun*) are intentionally excluded to avoid double counting:
/// traffic through a VPN still crosses en0/pdp_ip0.
final class NetworkSampler {
    struct Reading {
        var downBytesPerSecond: Double = 0
        var upBytesPerSecond: Double = 0
        var interfaces: [String] = []
    }

    private var previous: [String: (inBytes: UInt32, outBytes: UInt32)] = [:]
    private var previousTime: Date?

    func sample(now: Date = Date()) -> Reading {
        let current = readCounters()
        defer {
            previous = current
            previousTime = now
        }
        guard let previousTime else {
            return Reading(interfaces: current.keys.sorted())
        }
        let elapsed = now.timeIntervalSince(previousTime)
        guard elapsed > 0.1 else {
            return Reading(interfaces: current.keys.sorted())
        }
        var down: UInt64 = 0
        var up: UInt64 = 0
        for (name, counters) in current {
            guard let old = previous[name] else { continue }
            // UInt32 wrapping subtraction handles counter overflow.
            down += UInt64(counters.inBytes &- old.inBytes)
            up += UInt64(counters.outBytes &- old.outBytes)
        }
        return Reading(
            downBytesPerSecond: Double(down) / elapsed,
            upBytesPerSecond: Double(up) / elapsed,
            interfaces: current.keys.sorted()
        )
    }

    private func readCounters() -> [String: (inBytes: UInt32, outBytes: UInt32)] {
        var result: [String: (inBytes: UInt32, outBytes: UInt32)] = [:]
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return result }
        defer { freeifaddrs(addrs) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let addr = entry.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_LINK),
                  let data = entry.pointee.ifa_data else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            guard name == "en0" || name == "pdp_ip0" else { continue }
            let stats = data.assumingMemoryBound(to: if_data.self).pointee
            result[name] = (stats.ifi_ibytes, stats.ifi_obytes)
        }
        return result
    }

    static func format(_ bytesPerSecond: Double) -> String {
        let units = ["B/s", "KB/s", "MB/s", "GB/s"]
        var value = bytesPerSecond
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        if unit == 0 {
            return String(format: "%.0f %@", value, units[unit])
        } else if value >= 100 {
            return String(format: "%.0f %@", value, units[unit])
        } else if value >= 10 {
            return String(format: "%.1f %@", value, units[unit])
        } else {
            return String(format: "%.2f %@", value, units[unit])
        }
    }
}
