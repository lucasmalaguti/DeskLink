import Foundation

final class DeskLinkLogger {
    static let shared = DeskLinkLogger()
    var count = 0
    func info(_ message: String) { count += 1 }
}

@main enum MemoryRegression {
    static var checks = 0
    static func check(_ condition: Bool, _ label: String) {
        precondition(condition, "FAIL: \(label)")
        checks += 1
        print("PASS: \(label)")
        fflush(stdout)
    }

    static func main() throws {
        let decoder = FrameDecoder()
        let messages = [WireFrame(kind: .releaseAll, payload: Data()),
                        WireFrame(kind: .videoFrame, payload: Data((0..<251).map(UInt8.init))),
                        WireFrame(kind: .powerState, payload: Data("awake".utf8))]
        let batch = messages.reduce(into: Data()) { $0.append($1.encoded()) }
        for split in 0...batch.count {
            decoder.reset()
            let result = try decoder.append(Data(batch.prefix(split))) + decoder.append(Data(batch.dropFirst(split)))
            precondition(result.count == messages.count)
            for (actual, expected) in zip(result, messages) {
                precondition(actual.kind == expected.kind && actual.payload == expected.payload)
            }
            precondition(decoder.bufferedByteCount == 0)
        }
        check(true, "Every split of a mixed TCP batch preserves kinds, order, empty payloads and bytes")
        var bytewise: [WireFrame] = []
        for byte in batch { bytewise += try decoder.append(Data([byte])) }
        check(bytewise.count == messages.count && bytewise[1].payload == messages[1].payload,
              "One-byte TCP chunks reconstruct video without corruption")

        let held = try decoder.append(messages[1].encoded())[0]
        for _ in 0..<500 { _ = try decoder.append(batch) }
        check(held.payload == messages[1].payload, "Delivered payload is independently owned across later buffer reuse")
        _ = try decoder.append(Data(messages[1].encoded().prefix(20)))
        check(decoder.bufferedByteCount == 20, "Only incomplete network bytes remain pending")
        decoder.reset()
        check(decoder.bufferedByteCount == 0, "Reset releases an unfinished frame")
        for invalid in [Data([0, 0, 0, 0, 1]), Data([127, 255, 255, 255, 10]), Data([0, 0, 0, 1, 255])] {
            do { _ = try decoder.append(invalid); fatalError("Invalid frame accepted") }
            catch { check(decoder.bufferedByteCount == 0, "Malformed length/kind clears retained network data") }
        }

        for fragmented in [false, true] {
            try stress(fragmented: fragmented)
        }

        let sampler = SessionResources()
        sampler.start(role: "test")
        let count = DeskLinkLogger.shared.count
        for _ in 0..<10000 { sampler.sampleIfDue() }
        check(DeskLinkLogger.shared.count == count, "10,000 counter ticks do not create a memory-sample history or log flood")
        sampler.stop()
        let stoppedCount = DeskLinkLogger.shared.count
        sampler.sampleIfDue(now: ProcessInfo.processInfo.systemUptime + 3600)
        check(DeskLinkLogger.shared.count == stoppedCount, "Resource sampling stops with the session")
        print("All \(checks) memory regression checks passed; synthetic data only, no screen/input capture.")
    }

    static func stress(fragmented: Bool) throws {
        let decoder = FrameDecoder()
        let packet = WireFrame(kind: .videoFrame, payload: Data(repeating: 77, count: 65536)).encoded()
        if fragmented { _ = try decoder.append(Data(packet.prefix(3))) }
        let chunk = fragmented ? Data(packet.dropFirst(3)) + Data(packet.prefix(3)) : packet
        let baseline = ProcessMemorySnapshot.current()!.footprintMiB
        var peak = baseline
        let started = ProcessInfo.processInfo.systemUptime
        for index in 1...65536 { // 4 GiB traversed; never held at once.
            try autoreleasepool {
                let frames = try decoder.append(chunk)
                precondition(frames.count == 1 && frames[0].payload.count == 65536)
                precondition(frames[0].payload.first == 77 && frames[0].payload.last == 77)
            }
            if index % 4096 == 0 {
                let memory = ProcessMemorySnapshot.current()!.footprintMiB
                peak = max(peak, memory)
                // Fail fast instead of reproducing a multi-GB allocation.
                guard memory - baseline < 32 else {
                    fatalError("Memory grew by \(memory - baseline) MiB after \(index / 16) MiB traffic")
                }
            }
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        print(String(format: "4 GiB %@: start=%.2f MiB; peak=%.2f MiB; elapsed=%.2f s",
                     fragmented ? "fragmented" : "whole", baseline, peak, elapsed))
        check(peak - baseline < 32, "4 GiB \(fragmented ? "fragmented" : "whole") stream stays under the 32-MiB growth ceiling")
        check(decoder.bufferedByteCount == (fragmented ? 3 : 0), "Only the unfinished tail survives the stress run")
    }
}
