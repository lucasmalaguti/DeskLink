import CoreAudio
import Foundation

final class MicrophoneReceiver {
    var onStatus: ((MicrophoneStatus) -> Void)?
    private let queue = DispatchQueue(label: "com.desklink.microphone.receiver", qos: .userInteractive,
                                       autoreleaseFrequency: .workItem)
    private let limit = AudioWorkLimit()
    private var device = AudioObjectID(kAudioObjectUnknown) // Queue-owned.
    private var active = false
    private var muted = false
    private var received = false

    func start() {
        queue.async {
            self.active = true; self.received = false
            self.device = Self.findDevice()
            self.write(MicrophonePacket(sequence: 0, samples: []).encoded)
            self.report(self.device != kAudioObjectUnknown
                ? "Ready. Turn on the microphone in DeskLink on the companion Mac."
                : "The microphone component isn't installed on the main Mac.")
        }
    }

    func receive(_ data: Data) {
        guard data.count <= 12 + MicrophonePacket.packetFrames * 4,
              let packet = MicrophonePacket(data: data), limit.acquire() else { return }
        queue.async {
            defer { self.limit.release() }
            guard self.active, !self.muted else { return }
            self.write(data)
            guard self.device != kAudioObjectUnknown else { return }
            if !packet.samples.isEmpty, !self.received {
                self.received = true
                self.report("On. Choose “\(Self.deviceName() ?? Self.expectedName)” in an app on the main Mac.")
            } else if packet.samples.isEmpty {
                self.received = false
                self.report("The companion's microphone is off or muted.")
            }
        }
    }

    func setMuted(_ muted: Bool) {
        queue.async {
            self.muted = muted
            self.write(MicrophonePacket(sequence: 0, samples: []).encoded)
            self.received = false
            self.report(muted ? "Muted on the main Mac." : "Unmuted on the main Mac.")
        }
    }

    func stop() {
        queue.async {
            self.active = false
            self.write(MicrophonePacket(sequence: 0, samples: []).encoded)
            self.received = false
            self.report("The companion's microphone stopped. Apps hear silence.")
        }
    }

    private func report(_ message: String) {
        let status = MicrophoneStatus(available: active && device != kAudioObjectUnknown && !muted, message: message)
        DispatchQueue.main.async { [weak self] in self?.onStatus?(status) }
    }

    private func write(_ data: Data) {
        guard device != kAudioObjectUnknown else { return }
        var value: CFData = data as CFData
        var address = AudioObjectPropertyAddress(mSelector: 0x646c6d63, // 'dlmc'
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let result = withUnsafePointer(to: &value) {
            AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<CFData>.size), $0)
        }
        if result != noErr {
            device = kAudioObjectUnknown
            report("The virtual microphone didn't respond (\(result)). Restart this Mac after installing it.")
        }
    }

    /// The name given by the component in this version of DeskLink.
    static let expectedName = "DeskLink Microphone"

    /// An earlier component stays installed, with its own name, until the user replaces it.
    static func deviceName() -> String? {
        let device = findDevice()
        guard device != kAudioObjectUnknown else { return nil }
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr, let name else { return expectedName }
        return name.takeRetainedValue() as String
    }

    static func findDevice() -> AudioObjectID {
        var uid: CFString = "com.desklink.microphone.input.v1" as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let result = withUnsafePointer(to: &uid) {
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), $0, &size, &device)
        }
        var packetAddress = AudioObjectPropertyAddress(mSelector: 0x646c6d63,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        return result == noErr && AudioObjectHasProperty(device, &packetAddress) ? device : AudioObjectID(kAudioObjectUnknown)
    }
}
