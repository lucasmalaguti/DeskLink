import Foundation

/// Keychain lets only the version which saved a pairing key read it without asking for the
/// password. On the main Mac there may be no keyboard to type one: the companion's is the
/// one in use. So the version which leaves gives its keys to the one which arrives.
///
/// Each side first checks that the other process is DeskLink. Without that, any program of
/// this user could read the keys, or plant one of its own and then control this Mac.
final class KeyOffer {
    let name = "com.desklink.update.\(UUID().uuidString)"
    private let keys: Data
    private let port: mach_port_t
    private let requirement: String

    init?(_ keys: [String: Data], signedBy requirement: String) {
        guard let data = try? JSONEncoder().encode(keys), data.count <= Int(KERNEL_MESSAGE_CAPACITY) else { return nil }
        self.keys = data
        self.requirement = requirement
        port = KernelPortCreate(name)
        if port == mach_port_t(MACH_PORT_NULL) { return nil }
    }

    deinit { KernelPortClose(port) }

    /// Blocks until DeskLink has asked for them. Requests from anything else get no answer.
    func serve(for seconds: TimeInterval = 15) -> Bool {
        let limit = ProcessInfo.processInfo.systemUptime + seconds
        while let (_, sender, answer) = KeyHandover.receive(on: port, until: limit) {
            guard answer != mach_port_t(MACH_PORT_NULL) else { continue }
            guard UpdatePackage.isGenuine(sender, signedBy: requirement) else {
                DeskLinkLogger.shared.warning("Update: refused a request for the pairing keys from another program.")
                mach_port_deallocate(mach_task_self_, answer)
                continue
            }
            return keys.withUnsafeBytes { KernelMessageAnswer(answer, $0.baseAddress, UInt32($0.count)) }
        }
        return false
    }
}

enum KeyHandover {
    static func ask(_ name: String, signedBy requirement: String, for seconds: TimeInterval = 10) -> [String: Data]? {
        let port = KernelPortFind(name), answers = KernelPortCreate(nil)
        defer { KernelPortClose(answers) }
        guard port != mach_port_t(MACH_PORT_NULL), answers != mach_port_t(MACH_PORT_NULL),
              KernelMessageSend(port, answers),
              let (data, sender, _) = receive(on: answers, until: ProcessInfo.processInfo.systemUptime + seconds),
              UpdatePackage.isGenuine(sender, signedBy: requirement) else { return nil }
        return try? JSONDecoder().decode([String: Data].self, from: data)
    }

    fileprivate static func receive(on port: mach_port_t, until limit: TimeInterval) -> (Data, audit_token_t, mach_port_t)? {
        var bytes = [UInt8](repeating: 0, count: Int(KERNEL_MESSAGE_CAPACITY))
        defer { bytes.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        while true {
            let left = limit - ProcessInfo.processInfo.systemUptime
            guard left > 0 else { return nil }
            var sender = audit_token_t(), answer = mach_port_t(MACH_PORT_NULL)
            let count = KernelMessageReceive(port, &bytes, UInt32(left * 1_000) + 1, &sender, &answer)
            if count >= 0 { return (Data(bytes[0..<Int(count)]), sender, answer) }
        }
    }
}
