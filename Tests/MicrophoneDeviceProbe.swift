import CoreAudio
import Foundation

@main enum MicrophoneDeviceProbe {
    static func main() {
        let device = MicrophoneReceiver.findDevice()
        guard device != kAudioObjectUnknown else {
            print("NOT_LOADED: DeskLink Microphone installed but not published yet; restart main Mac to load it. No audio service was restarted.")
            exit(2)
        }
        print("LOADED: DeskLink microphone AudioDeviceID=\(device)")
        var address = AudioObjectPropertyAddress(mSelector: 0x646c6d63,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var data: CFData = MicrophonePacket(sequence: 0, samples: []).encoded as CFData
        let status = withUnsafePointer(to: &data) {
            AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<CFData>.size), $0)
        }
        guard status == noErr else { print("FAIL: Core Audio rejected the explicit silence packet: \(status)"); exit(1) }
        print("PASS: Installed Core Audio device accepts CFData IPC; silence only, NO microphone captured.")
    }
}
