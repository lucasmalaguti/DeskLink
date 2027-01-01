import AVFoundation
import Foundation

final class MicrophoneCapture {
    var onStatus: ((String) -> Void)?
    private let queue = DispatchQueue(label: "com.desklink.microphone.capture", qos: .userInteractive,
                                       autoreleaseFrequency: .workItem)
    private var engine: AVAudioEngine?
    private var generation = UUID() // Main-owned; capture callbacks use their own token.
    private var starting = false
    private var packetTimer: DispatchSourceTimer?

    func start(send: @escaping (Data, @escaping () -> Void) -> Void) {
        guard engine == nil, !starting else { return }
        starting = true
        let token = UUID(); generation = token
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: begin(token: token, send: send)
        case .notDetermined:
            onStatus?("macOS is asking for your permission.")
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] allowed in
                DispatchQueue.main.async {
                    guard let self, self.generation == token else { return }
                    if allowed { self.begin(token: token, send: send) }
                    else { self.starting = false; self.onStatus?("Allow DeskLink in System Settings → Privacy & Security → Microphone.") }
                }
            }
        default:
            starting = false
            onStatus?("Allow DeskLink in System Settings → Privacy & Security → Microphone, then reopen DeskLink.")
        }
    }

    private func begin(token: UUID, send: @escaping (Data, @escaping () -> Void) -> Void) {
        guard generation == token else { return }
        let engine = AVAudioEngine()
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              let converter = MicrophoneConverter(source: format) else {
            starting = false; onStatus?("This Mac's default sound input isn't available."); return
        }
        let work = AudioWorkLimit()
        let transport = AudioWorkLimit()
        let stream = MicrophonePacketizer()
        let pacer = MicrophonePacer()
        node.installTap(onBus: 0, bufferSize: 960, format: format) { [weak self] buffer, _ in
            guard let self, work.acquire() else { return }
            // The audio engine reuses tap memory. Copy at most two buffers;
            // never retain the engine's buffer in an unbounded dispatch queue.
            guard buffer.frameLength <= 8192,
                  let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength) else {
                work.release(); return
            }
            copy.frameLength = buffer.frameLength
            let sources = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            let destinations = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
            for index in 0..<min(sources.count, destinations.count) {
                if let source = sources[index].mData, let destination = destinations[index].mData {
                    memcpy(destination, source, Int(min(sources[index].mDataByteSize, destinations[index].mDataByteSize)))
                }
            }
            self.queue.async {
                defer { work.release() }
                autoreleasepool {
                    guard let output = converter.convert(copy), let samples = output.floatChannelData?[0] else { return }
                    stream.append(UnsafeBufferPointer(start: samples, count: Int(output.frameLength))) { payload in
                        pacer.append(payload)
                    }
                }
            }
        }
        do {
            engine.prepare()
            try engine.start()
            self.engine = engine
            starting = false
            // A tap may deliver 4096 hardware frames despite asking for 960.
            // Pace those batches at 20 ms; a two-packet network limit must not
            // discard half of a normal hardware callback's audio.
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(20), repeating: .milliseconds(20))
            timer.setEventHandler { [weak self] in
                guard let payload = pacer.pop(), transport.acquire() else { return }
                let queued = ProcessInfo.processInfo.systemUptime
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == token, self.engine != nil,
                          ProcessInfo.processInfo.systemUptime - queued <= 0.12 else { transport.release(); return }
                    send(payload) { transport.release() }
                }
            }
            packetTimer = timer
            timer.resume()
            onStatus?("On. Sending this Mac's default sound input.")
        } catch {
            node.removeTap(onBus: 0)
            engine.stop()
            starting = false
            onStatus?("The microphone couldn't start: \(error.localizedDescription)")
        }
    }

    func stop() {
        packetTimer?.cancel(); packetTimer = nil
        generation = UUID(); starting = false
        if let engine { engine.inputNode.removeTap(onBus: 0); engine.stop() }
        engine = nil
    }

    deinit { packetTimer?.cancel(); if let engine { engine.inputNode.removeTap(onBus: 0); engine.stop() } }
}

/// Also exercised with synthetic buffers: no AVAudioEngine or microphone
/// permission is needed to validate sample-rate/channel conversion.
final class MicrophoneConverter {
    private let converter: AVAudioConverter
    private let source: AVAudioFormat
    private let target: AVAudioFormat
    init?(source: AVAudioFormat) {
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32,
            sampleRate: MicrophonePacket.sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: source, to: target) else { return nil }
        self.source = source; self.target = target; self.converter = converter
    }
    func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * target.sampleRate / source.sampleRate)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true; status.pointee = .haveData; return buffer
        }
        return error == nil ? output : nil
    }
}

/// Conversion-queue owned. At most 240 ms of not-yet-paced audio; overload
/// drops the oldest packet instead of growing latency/memory indefinitely.
final class MicrophonePacer {
    private var packets: [Data] = []
    var count: Int { packets.count }
    func append(_ packet: Data) {
        if packets.count == 12 { packets.removeFirst() }
        packets.append(packet)
    }
    func pop() -> Data? { packets.isEmpty ? nil : packets.removeFirst() }
}

/// Fixed capacity: an incomplete packet is always below 20 ms, never a growing
/// Data slice. Only the microphone conversion queue accesses this object.
final class MicrophonePacketizer {
    private var pending: [Float] = []
    private var sequence: UInt64 = 0
    init() { pending.reserveCapacity(MicrophonePacket.packetFrames) }
    func append(_ samples: UnsafeBufferPointer<Float>, emit: (Data) -> Void) {
        for sample in samples {
            pending.append(sample)
            if pending.count == MicrophonePacket.packetFrames {
                sequence &+= 1
                emit(MicrophonePacket(sequence: sequence, samples: pending).encoded)
                pending.removeAll(keepingCapacity: true)
            }
        }
    }
}
