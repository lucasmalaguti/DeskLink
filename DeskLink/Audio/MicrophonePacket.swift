import Foundation

/// Fixed, versioned wire/driver format: 48 kHz, mono, Float32 little-endian.
/// A stop packet has no samples; no audio is recorded to disk.
struct MicrophonePacket {
    static let sampleRate = 48_000.0
    static let packetFrames = 960 // 20 ms
    let sequence: UInt64
    let samples: [Float]

    var encoded: Data {
        var result = Data([1, samples.isEmpty ? 0 : 1, UInt8(samples.count >> 8), UInt8(samples.count & 255)])
        var sequence = sequence.bigEndian
        withUnsafeBytes(of: &sequence) { result.append(contentsOf: $0) }
        for sample in samples {
            var bits = (sample.isFinite ? min(1, max(-1, sample)) : 0).bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { result.append(contentsOf: $0) }
        }
        return result
    }

    init(sequence: UInt64, samples: [Float]) {
        precondition(samples.count <= Self.packetFrames)
        self.sequence = sequence
        self.samples = samples
    }

    init?(data: Data) {
        guard data.count >= 12, data[data.startIndex] == 1 else { return nil }
        let bytes = [UInt8](data)
        let count = Int(bytes[2]) << 8 | Int(bytes[3])
        guard count <= Self.packetFrames, data.count == 12 + count * 4,
              bytes[1] == (count == 0 ? 0 : 1) else { return nil }
        sequence = bytes[4..<12].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        var decoded: [Float] = []
        decoded.reserveCapacity(count)
        for index in 0..<count {
            let base = 12 + index * 4
            let bits = UInt32(bytes[base]) | UInt32(bytes[base + 1]) << 8
                | UInt32(bytes[base + 2]) << 16 | UInt32(bytes[base + 3]) << 24
            let value = Float(bitPattern: bits)
            guard value.isFinite, abs(value) <= 1 else { return nil }
            decoded.append(value)
        }
        samples = decoded
    }
}

struct MicrophoneStatus: Codable {
    let available: Bool
    let message: String
}

/// Nonblocking admission before dispatching work: queued buffers cannot grow
/// while either the transport or Core Audio IPC is slow.
final class AudioWorkLimit {
    private let lock = NSLock()
    private var pending = 0
    private let maximum: Int
    init(maximum: Int = 2) { self.maximum = maximum }
    func acquire() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard pending < maximum else { return false }
        pending += 1
        return true
    }
    func release() { lock.lock(); pending = max(0, pending - 1); lock.unlock() }
}
