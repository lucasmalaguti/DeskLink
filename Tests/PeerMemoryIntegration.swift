import Foundation
import Network

// No Keychain, application listener port, screen capture or input injection.
enum PairingStore { static let receiverID = "memory-test-only" }
final class DeskLinkLogger {
    static let shared = DeskLinkLogger()
    func info(_ message: String) {}
}

@main enum PeerMemoryIntegration {
    static let queue = DispatchQueue(label: "desklink.tests.memory", autoreleaseFrequency: .workItem)
    static let keys = [("memory-test", Data(repeating: 0x47, count: 32))]
    static let target = CommandLine.arguments.contains("--long") ? 524_288 : 65_536 // 32 or 4 GiB, streamed.
    static let sample = Data(repeating: 83, count: 65_536)
    static var listener: NWListener?
    static var client: PeerConnection?
    static var accepted: PeerConnection?
    static var sent = 0
    static var received = 0
    static var ending = false
    static var baseline = 0.0
    static var warmed: Double?
    static var peak = 0.0
    static var started = ProcessInfo.processInfo.systemUptime

    static func main() throws {
        started = ProcessInfo.processInfo.systemUptime
        let parameters = NetworkSupport.tcpParameters(keys: keys)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        Self.listener = listener
        baseline = ProcessMemorySnapshot.current()!.footprintMiB
        peak = baseline
        listener.newConnectionHandler = { connection in
            let peer = PeerConnection(acceptedConnection: connection, queue: queue)
            peer.trust() // As after authentication.
            accepted = peer
            peer.onFrame = receive
            peer.onStateChange = { state in
                if case .failed(let error) = state { finish(error: error) }
            }
            peer.start()
        }
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state { finish(error: error.localizedDescription) }
            if case .ready = state, let port = listener.port {
                let client = PeerConnection(endpoint: .hostPort(host: "127.0.0.1", port: port),
                    parameters: NetworkSupport.tcpParameters(keys: keys), callbackQueue: queue)
                Self.client = client
                client.onStateChange = { state in
                    if case .failed(let error) = state { finish(error: error) }
                    if case .ready = state { sendNext(); sendNext() }
                }
                client.start()
            }
        }
        listener.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 90) { finish(error: "Loopback test timed out") }
        dispatchMain()
    }

    static func sendNext() {
        guard !ending, sent < target else { return }
        sent += 1
        let message = VideoFrameMessage(sequenceNumber: UInt64(sent), isKeyFrame: sent % 240 == 1, encodedSample: sample)
        client?.send(kind: .videoFrame, payload: message.encoded) { sendNext() }
    }

    static func receive(_ wire: WireFrame) {
        guard !ending else { return }
        guard wire.kind == .videoFrame, let frame = VideoFrameMessage(data: wire.payload),
              frame.sequenceNumber == UInt64(received + 1), frame.encodedSample.count == sample.count,
              frame.encodedSample.first == 83, frame.encodedSample.last == 83 else {
            finish(error: "Frame data/order changed"); return
        }
        received += 1
        if received % 4096 == 0 {
            let memory = ProcessMemorySnapshot.current()!.footprintMiB
            if warmed == nil { warmed = memory }
            peak = max(peak, memory)
            print(String(format: "TLS loopback: traffic=%d MiB; footprint=%.2f MiB; elapsed=%.1f s",
                received / 16, memory, ProcessInfo.processInfo.systemUptime - started))
            fflush(stdout)
            if memory > 256 || memory - (warmed ?? baseline) > 64 {
                finish(error: "Memory ceiling exceeded; aborting safely"); return
            }
        }
        if received == target { finish(error: nil) }
    }

    static func finish(error: String?) {
        guard !ending else { return }
        ending = true
        client?.cancel(); accepted?.cancel(); listener?.cancel()
        client = nil; accepted = nil; listener = nil
        queue.asyncAfter(deadline: .now() + 1) {
            print(String(format: "Memory: baseline=%.2f MiB; warmed=%.2f MiB; peak=%.2f MiB; after=%.2f MiB",
                baseline, warmed ?? 0, peak, ProcessMemorySnapshot.current()!.footprintMiB))
            if let error { print("FAIL: \(error)"); exit(1) }
            print("PASS: \(target) video messages (\(target / 16384) GiB) arrive intact and in order through real TLS PeerConnection")
            print("PASS: Sender + receiver memory remains within 64 MiB of warmed baseline, below the 256-MiB safety cap")
            exit(0)
        }
    }
}
