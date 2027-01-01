import Darwin
import Foundation
import SystemConfiguration

enum WakeOnLAN {
    /// What macOS returns instead of a real address when an ordinary app reads
    /// link-level data (getifaddrs). A packet sent to it wakes nobody.
    static let hiddenAddress = "02:00:00:00:00:00"

    /// SystemConfiguration still reports the physical addresses to apps.
    static func hardwareAddresses() -> [String] {
        let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        let addresses = interfaces.compactMap { interface -> String? in
            guard let name = SCNetworkInterfaceGetBSDName(interface) as String?, name.hasPrefix("en"),
                  let address = (SCNetworkInterfaceGetHardwareAddressString(interface) as String?)?.lowercased(),
                  packet(for: address) != nil else { return nil }
            return address
        }
        return Set(addresses).sorted()
    }

    static func packet(for address: String) -> Data? {
        let parts = address.split(separator: ":")
        let bytes = parts.compactMap { UInt8($0, radix: 16) }
        guard address != hiddenAddress, parts.count == 6, bytes.count == 6 else { return nil }
        return Data([UInt8](repeating: 0xff, count: 6) + Array(repeating: bytes, count: 16).flatMap { $0 })
    }

    static func wake(addresses: [String]) {
        DispatchQueue.global(qos: .userInitiated).async {
            let socketFD = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard socketFD >= 0 else {
                DeskLinkLogger.shared.warning("Wake signal not sent: error \(errno) opening the socket.")
                return
            }
            defer { close(socketFD) }
            var enabled: Int32 = 1
            setsockopt(socketFD, SOL_SOCKET, SO_BROADCAST, &enabled, socklen_t(MemoryLayout<Int32>.size))
            var destinations = Set(["255.255.255.255"])
            var list: UnsafeMutablePointer<ifaddrs>?
            if getifaddrs(&list) == 0 {
                var entry = list
                while let value = entry {
                    defer { entry = value.pointee.ifa_next }
                    guard let addr = value.pointee.ifa_addr, let mask = value.pointee.ifa_netmask,
                          Int32(addr.pointee.sa_family) == AF_INET,
                          value.pointee.ifa_flags & UInt32(IFF_UP | IFF_BROADCAST) == UInt32(IFF_UP | IFF_BROADCAST) else { continue }
                    let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                    let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                    var broadcast = in_addr(s_addr: ip | ~netmask)
                    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &broadcast, &buffer, socklen_t(buffer.count)) != nil {
                        destinations.insert(String(cString: buffer))
                    }
                }
                freeifaddrs(list)
            }
            let packets = addresses.compactMap { packet(for: $0) }
            var sent = 0
            var failures: [String] = []
            for destination in destinations.sorted() {
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = UInt16(9).bigEndian
                inet_pton(AF_INET, destination, &address.sin_addr)
                for packet in packets {
                    packet.withUnsafeBytes { bytes in
                        withUnsafePointer(to: &address) { pointer in
                            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                if sendto(socketFD, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == bytes.count {
                                    sent += 1
                                } else {
                                    failures.append("\(destination): error \(errno)")
                                }
                            }
                        }
                    }
                }
            }
            // Counts and broadcast addresses only; hardware addresses stay out of the log.
            let summary = "Wake signal: \(packets.count) hardware address(es), \(sent) packet(s) over \(destinations.sorted().joined(separator: ", "))"
            if sent == 0 || !failures.isEmpty {
                DeskLinkLogger.shared.warning(summary + "; failures: \(failures.isEmpty ? "no valid address" : Set(failures).sorted().joined(separator: ", ")).")
            } else {
                DeskLinkLogger.shared.info(summary + ".")
            }
        }
    }
}
