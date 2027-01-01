import AVFoundation
import Foundation

@main enum AudioRecoveryTests {
    static var checks = 0
    static func check(_ result: Bool, _ message: String) {
        precondition(result, "FAIL: \(message)")
        checks += 1; print("PASS: \(message)")
    }
    static func main() {
        let original = MicrophonePacket(sequence: 0x0102030405060708, samples: [0, 0.5, -0.5, 1, -1])
        let decoded = MicrophonePacket(data: original.encoded)
        check(decoded?.sequence == original.sequence && decoded?.samples == original.samples, "PCM packet preserves samples and full sequence number")
        check(original.encoded.prefix(4) == Data([1, 1, 0, 5]), "Wire format has a fixed version, flags and big-endian frame count")
        let stop = MicrophonePacket(sequence: 0, samples: [])
        check(stop.encoded.count == 12 && MicrophonePacket(data: stop.encoded)?.samples.isEmpty == true, "Stop is an explicit empty microphone packet")
        let sanitized = MicrophonePacket(sequence: 1, samples: [.nan, .infinity, -2, 2]).encoded
        check(MicrophonePacket(data: sanitized)?.samples == [0, 0, -1, 1], "Capture-side invalid samples are silenced/clamped")
        for length in 0..<12 { precondition(MicrophonePacket(data: Data(repeating: 0, count: length)) == nil) }
        check(true, "Truncated headers are rejected")
        var invalid = original.encoded; invalid[0] = 2
        check(MicrophonePacket(data: invalid) == nil, "Unknown microphone protocol is rejected")
        invalid = original.encoded; invalid[1] = 9
        check(MicrophonePacket(data: invalid) == nil, "Invalid packet flags are rejected")
        invalid = original.encoded; invalid[2] = 255
        check(MicrophonePacket(data: invalid) == nil, "Oversized frame counts are rejected before sample allocation")
        invalid = original.encoded; invalid.append(1)
        check(MicrophonePacket(data: invalid) == nil, "Trailing bytes cannot be interpreted as microphone data")
        invalid = original.encoded; invalid.replaceSubrange(12..<16, with: [0, 0, 192, 127])
        check(MicrophonePacket(data: invalid) == nil, "Nonfinite samples received from the network are rejected")
        let limiter = AudioWorkLimit(maximum: 2)
        check(limiter.acquire() && limiter.acquire() && !limiter.acquire(), "At most two microphone buffers enter a work queue")
        limiter.release()
        check(limiter.acquire() && !limiter.acquire(), "Completion releases exactly one admission slot")
        let packetizer = MicrophonePacketizer()
        let samples = [Float](repeating: 0.125, count: 1450)
        var packets = 0
        var sequence = UInt64(0)
        for _ in 0..<10000 {
            samples.withUnsafeBufferPointer { buffer in
                packetizer.append(buffer) { data in
                    let packet = MicrophonePacket(data: data)!
                    precondition(packet.samples.count == 960 && packet.sequence == sequence + 1)
                    sequence = packet.sequence; packets += 1
                }
            }
        }
        check(packets == 14_500_000 / 960, "Uneven hardware buffers produce intact 20-ms PCM packets without an expanding history")
        let pacer = MicrophonePacer()
        for sequence in 1...5 { pacer.append(MicrophonePacket(sequence: UInt64(sequence), samples: [0]).encoded) }
        check((1...5).allSatisfy { MicrophonePacket(data: pacer.pop()!)?.sequence == UInt64($0) },
              "A normal multi-packet hardware callback is paced in order without dropping its tail")
        check(pacer.pop() == nil, "An empty pacer does not repeat old audio")
        for sequence in 1...100 { pacer.append(MicrophonePacket(sequence: UInt64(sequence), samples: [0]).encoded) }
        check(pacer.count == 12 && MicrophonePacket(data: pacer.pop()!)?.sequence == 89,
              "Overload retains at most 12 packets and discards oldest audio rather than accumulating latency")
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 2, interleaved: false)!
        let converter = MicrophoneConverter(source: format)!
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        input.frameLength = 4096
        for channel in 0..<2 { for frame in 0..<4096 { input.floatChannelData![channel][frame] = 0.25 } }
        var convertedFrames = 0
        var peak: Float = 0
        var validFormat = true
        for _ in 0..<30 {
            let result = converter.convert(input)!
            convertedFrames += Int(result.frameLength)
            validFormat = validFormat && result.format.sampleRate == 48000 && result.format.channelCount == 1
            for frame in 0..<Int(result.frameLength) { peak = max(peak, abs(result.floatChannelData![0][frame])) }
        }
        check(validFormat, "Real AVAudioConverter turns 44.1-kHz stereo into 48-kHz mono without microphone access")
        check(abs(Double(convertedFrames) - 30 * 4096 * 48000 / 44100) < 256,
              "Resampling preserves duration across uneven hardware buffers")
        check(peak > 0.1 && peak < 0.6, "Converted synthetic signal is audible and bounded, not silent or overflowing")
        var recovery = ConnectionRecovery()
        check(recovery.nextDelay() == nil, "No retry before an authenticated session")
        recovery.arm()
        check((0..<8).map { _ in recovery.nextDelay()! } == [1, 2, 4, 8, 15, 30, 30, 30], "Network retries use capped backoff rather than a busy loop")
        recovery.cancel()
        check(recovery.nextDelay() == nil && !recovery.enabled, "Explicit disconnect cancels the retry policy")
        recovery.arm()
        check(recovery.nextDelay() == 1 && recovery.attempt == 1, "Successful session can reset the next recovery budget")
        print("All \(checks) audio/recovery model checks passed. No microphone captured or driver installed.")
    }
}
