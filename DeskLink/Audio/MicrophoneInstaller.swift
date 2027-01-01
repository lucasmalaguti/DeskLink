import AppKit

enum MicrophoneInstaller {
    static func open() {
        guard let url = Bundle.main.url(forResource: "DeskLink Microphone", withExtension: "pkg") else { return }
        NSWorkspace.shared.open(url)
    }
}
