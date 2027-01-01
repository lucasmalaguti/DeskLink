import Darwin
import Foundation
import Network
import Security

enum NetworkSupport {
    static let peerToPeerKey = "desklinkPeerToPeer"

    /// Direct Wi-Fi between the Macs (AWDL) shares the radio with the normal network:
    /// each Mac leaves its channel for up to 100 ms about twice a second, even when
    /// the session itself uses another route. Only useful without a common network.
    static func allowsPeerToPeer(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: peerToPeerKey)
    }

    static func tcpParameters(requiredInterface: NWInterface? = nil, keys: [(String, Data)] = []) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 3
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3

        let tls = keys.isEmpty ? nil : NWProtocolTLS.Options()
        if let options = tls?.securityProtocolOptions {
            // Network.framework PSK support uses TLS 1.2 (Apple TN3213).
            sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
            sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
            sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
            // Every connection proves its own key: nothing carries over from a pairing, whose key is public.
            sec_protocol_options_set_tls_resumption_enabled(options, false)
            sec_protocol_options_set_tls_tickets_enabled(options, false)
            for (identity, key) in keys {
                let identityData = Data(identity.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
                let keyData = key.withUnsafeBytes { DispatchData(bytes: $0) }
                sec_protocol_options_add_pre_shared_key(options, keyData as __DispatchData, identityData as __DispatchData)
            }
        }
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = allowsPeerToPeer()
        parameters.allowLocalEndpointReuse = true
        parameters.serviceClass = .responsiveData
        parameters.requiredInterface = requiredInterface
        return parameters
    }

    static func pathDescription(_ path: NWPath?, preferredInterface: NWInterface? = nil) -> String {
        if let preferredInterface {
            return interfaceDescription(preferredInterface)
        }
        guard let path else { return "No route yet" }
        if path.usesInterfaceType(.wiredEthernet) {
            return "Ethernet / Thunderbolt Bridge"
        }
        if path.usesInterfaceType(.wifi) {
            return "Wi‑Fi"
        }
        if path.usesInterfaceType(.loopback) {
            return "This Mac (loopback)"
        }
        if path.usesInterfaceType(.cellular) {
            return "Cellular"
        }
        return "Local network"
    }

    static func interfaceDescription(_ interface: NWInterface?) -> String {
        guard let interface else { return "Automatic route" }
        if isThunderbolt(interface) {
            return "Thunderbolt Bridge (\(interface.name))"
        }
        switch interface.type {
        case .wiredEthernet:
            return "Ethernet (\(interface.name))"
        case .wifi:
            return "Wi‑Fi (\(interface.name))"
        case .loopback:
            return "This Mac (\(interface.name))"
        case .cellular:
            return "Cellular (\(interface.name))"
        case .other:
            return "Local network (\(interface.name))"
        @unknown default:
            return "Local network (\(interface.name))"
        }
    }

    /// Without the system's own name for the interface, which only helps in the logs.
    static func plainName(_ description: String) -> String {
        description.components(separatedBy: " (").first ?? description
    }

    static func interfacePriority(_ interface: NWInterface?) -> Int {
        guard let interface else { return 4 }
        if isThunderbolt(interface) { return 0 }
        switch interface.type {
        case .wiredEthernet: return 1
        case .wifi: return 2
        case .other: return 3
        default: return 4
        }
    }

    static func bonjourTXTRecord() -> NWTXTRecord {
        var values = [
            "receiverID": PairingStore.receiverID,
            "host": localHostName(),
            "protocol": "\(AppConstants.protocolVersion)"
        ]

        if let address = numericAddress(on: "bridge0", family: AF_INET),
           bridgeIPv4(address) != nil {
            values["bridge4"] = address
        }
        if let address = numericAddress(on: "bridge0", family: AF_INET6) {
            values["bridge6"] = address
        }
        if let address = numericAddress(on: "awdl0", family: AF_INET6) {
            values["awdl6"] = address
        }
        if let address = numericAddress(on: "en0", family: AF_INET) {
            values["ethernet4"] = address
        }
        if let address = numericAddress(on: "en1", family: AF_INET) {
            values["wifi4"] = address
        }

        return NWTXTRecord(values)
    }

    static func directEndpoint(
        from txtRecord: NWTXTRecord?,
        interface: NWInterface?
    ) -> NWEndpoint? {
        guard let txtRecord, let interface else { return nil }

        let host: String?
        if interface.name == "awdl0", let address = txtRecord["awdl6"] {
            host = scopedIPv6Address(address, interfaceName: interface.name)
        } else {
            switch interface.type {
            case .wiredEthernet:
                host = txtRecord["ethernet4"] ?? txtRecord["host"]
            case .wifi:
                host = txtRecord["wifi4"] ?? txtRecord["host"]
            default:
                host = txtRecord["host"]
            }
        }

        guard let host, !host.isEmpty else { return nil }
        return .hostPort(
            host: NWEndpoint.Host(host),
            port: AppConstants.defaultPort
        )
    }

    static func isThunderbolt(_ interface: NWInterface) -> Bool {
        interface.name == "bridge0" ||
        interface.name.localizedCaseInsensitiveContains("thunderbolt")
    }

    struct IPv4Subnet {
        let address: IPv4Address
        let netmask: IPv4Address

        func contains(_ remote: IPv4Address) -> Bool {
            address != remote && netmask.rawValue.contains(where: { $0 != 0 }) &&
                zip(zip(address.rawValue, remote.rawValue), netmask.rawValue).allSatisfy { pair, mask in
                    (pair.0 & mask) == (pair.1 & mask)
                }
        }
    }

    static func bridgeEndpoints(
        from record: NWTXTRecord?,
        interfaceName: String,
        service: NWEndpoint
    ) -> [NWEndpoint] {
        bridgeEndpoints(ipv4: record?["bridge4"], ipv6: record?["bridge6"], interfaceName: interfaceName,
                        localSubnets: ipv4Subnets(on: interfaceName), service: service)
    }

    // Keep all alternatives on the selected Thunderbolt interface. Prefer the
    // working IPv4 path when both ends are on the same bridge subnet.
    static func bridgeEndpoints(
        ipv4: String?, ipv6: String?, interfaceName: String,
        localSubnets: [IPv4Subnet], service: NWEndpoint
    ) -> [NWEndpoint] {
        var endpoints: [NWEndpoint] = []
        if let ipv4, let address = bridgeIPv4(ipv4), localSubnets.contains(where: { $0.contains(address) }) {
            endpoints.append(.hostPort(host: .ipv4(address), port: AppConstants.defaultPort))
        }
        if let ipv6, let unscoped = ipv6.split(separator: "%").first, IPv6Address(String(unscoped)) != nil {
            endpoints.append(.hostPort(host: NWEndpoint.Host(scopedIPv6Address(ipv6, interfaceName: interfaceName)),
                                       port: AppConstants.defaultPort))
        }
        endpoints.append(service) // Resolve again if an advertised literal went stale.
        return endpoints
    }

    private static func bridgeIPv4(_ value: String) -> IPv4Address? {
        guard let address = IPv4Address(value), let first = address.rawValue.first,
              first != 0, first != 127, first < 224 else { return nil }
        return address
    }

    private static func ipv4Subnets(on interfaceName: String) -> [IPv4Subnet] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var subnets: [IPv4Subnet] = []
        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = current {
            let interface = entry.pointee
            current = interface.ifa_next
            guard interface.ifa_flags & UInt32(IFF_UP) != 0,
                  String(cString: interface.ifa_name) == interfaceName,
                  let socket = interface.ifa_addr, Int32(socket.pointee.sa_family) == AF_INET,
                  let mask = interface.ifa_netmask else { continue }
            func decode(_ pointer: UnsafePointer<sockaddr>) -> IPv4Address? {
                pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    var value = $0.pointee.sin_addr
                    return withUnsafeBytes(of: &value) { IPv4Address(Data($0)) }
                }
            }
            if let address = decode(UnsafePointer(socket)), let netmask = decode(UnsafePointer(mask)) {
                subnets.append(IPv4Subnet(address: address, netmask: netmask))
            }
        }
        return subnets
    }

    private static func localHostName() -> String {
        let hostName = ProcessInfo.processInfo.hostName
        if hostName.lowercased().hasSuffix(".local") {
            return hostName
        }
        return "\(hostName).local"
    }

    private static func scopedIPv6Address(
        _ address: String,
        interfaceName: String
    ) -> String {
        let unscopedAddress = address.split(separator: "%", maxSplits: 1)
            .first
            .map(String.init) ?? address
        return "\(unscopedAddress)%\(interfaceName)"
    }

    private static func numericAddress(
        on interfaceName: String,
        family: Int32
    ) -> String? {
        var firstAddress: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&firstAddress) == 0, let firstAddress else {
            return nil
        }
        defer { freeifaddrs(firstAddress) }

        var current: UnsafeMutablePointer<ifaddrs>? = firstAddress
        while let address = current {
            defer { current = address.pointee.ifa_next }

            guard let socketAddress = address.pointee.ifa_addr,
                  Int32(socketAddress.pointee.sa_family) == family,
                  String(cString: address.pointee.ifa_name) == interfaceName else {
                continue
            }

            let flags = Int32(address.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else {
                continue
            }

            if family == AF_INET {
                var value = socketAddress.withMemoryRebound(
                    to: sockaddr_in.self,
                    capacity: 1
                ) { $0.pointee.sin_addr }
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &value, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                    continue
                }
                return String(cString: buffer)
            }

            if family == AF_INET6 {
                var value = socketAddress.withMemoryRebound(
                    to: sockaddr_in6.self,
                    capacity: 1
                ) { $0.pointee.sin6_addr }
                var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                guard inet_ntop(AF_INET6, &value, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil else {
                    continue
                }
                return String(cString: buffer)
            }
        }

        return nil
    }
}
