import Foundation
import Network
import dnssd

/// Main-queue only. A failed Bonjour object is terminal; keep at most one
/// replacement scheduled and never revive an explicitly stopped service.
final class BonjourRecovery {
    private var policy = ConnectionRecovery()
    private var pending: DispatchWorkItem?
    private var generation = 0
    var isPending: Bool { pending != nil }

    static func isTransient(_ error: NWError) -> Bool {
        switch error {
        case .dns(let code):
            return code == kDNSServiceErr_ServiceNotRunning || code == kDNSServiceErr_DefunctConnection
        case .posix(let code):
            return [.ENETDOWN, .ENETUNREACH, .ECONNRESET, .ECANCELED].contains(code)
        default: return false
        }
    }

    func schedule(_ restart: @escaping () -> Void) -> Int {
        if !policy.enabled { policy.arm() }
        pending?.cancel()
        generation += 1
        let ticket = generation
        let delay = policy.nextDelay() ?? 1
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == ticket else { return }
            self.pending = nil
            restart()
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        return Int(delay)
    }

    func cancel() {
        generation += 1
        pending?.cancel()
        pending = nil
        policy.cancel()
    }
}

/// Small value-state policy, independent of capture/transport, so retries can
/// be verified without physical input or waiting for real cables/timeouts.
struct ConnectionRecovery {
    private(set) var enabled = false
    private(set) var attempt = 0
    mutating func arm() { enabled = true; attempt = 0 }
    mutating func cancel() { enabled = false; attempt = 0 }
    mutating func nextDelay() -> TimeInterval? {
        guard enabled else { return nil }
        let values: [TimeInterval] = [1, 2, 4, 8, 15, 30]
        let result = values[min(attempt, values.count - 1)]
        attempt += 1
        return result
    }
}
