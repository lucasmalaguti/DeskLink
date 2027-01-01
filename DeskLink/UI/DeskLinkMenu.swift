import AppKit
import SwiftUI

/// A native template symbol derived from the supplied connected-laptop/monitor mark.
/// Vector strokes remain crisp at the menu bar's 18-point height and adapt to light/dark mode.
enum DeskLinkMenuIcon {
    static var image: NSImage {
        let image = NSImage(size: NSSize(width: 27, height: 18), flipped: false) { _ in
            let path = NSBezierPath()
            path.lineWidth = 1.5
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.move(to: NSPoint(x: 1.5, y: 3))
            path.line(to: NSPoint(x: 13, y: 3))
            path.move(to: NSPoint(x: 3, y: 3))
            path.line(to: NSPoint(x: 3, y: 9))
            path.curve(to: NSPoint(x: 5, y: 11), controlPoint1: NSPoint(x: 3, y: 10.3), controlPoint2: NSPoint(x: 3.7, y: 11))
            path.line(to: NSPoint(x: 10, y: 11))
            path.curve(to: NSPoint(x: 12, y: 9), controlPoint1: NSPoint(x: 11.3, y: 11), controlPoint2: NSPoint(x: 12, y: 10.3))
            path.line(to: NSPoint(x: 12, y: 8))
            path.curve(to: NSPoint(x: 14, y: 6), controlPoint1: NSPoint(x: 12, y: 6.7), controlPoint2: NSPoint(x: 12.7, y: 6))
            path.line(to: NSPoint(x: 15, y: 6))
            path.curve(to: NSPoint(x: 15, y: 10), controlPoint1: NSPoint(x: 18, y: 6), controlPoint2: NSPoint(x: 18, y: 10))
            path.curve(to: NSPoint(x: 14, y: 11), controlPoint1: NSPoint(x: 14.3, y: 10), controlPoint2: NSPoint(x: 14, y: 10.3))
            path.line(to: NSPoint(x: 14, y: 14))
            path.curve(to: NSPoint(x: 16, y: 16), controlPoint1: NSPoint(x: 14, y: 15.3), controlPoint2: NSPoint(x: 14.7, y: 16))
            path.line(to: NSPoint(x: 23, y: 16))
            path.curve(to: NSPoint(x: 25, y: 14), controlPoint1: NSPoint(x: 24.3, y: 16), controlPoint2: NSPoint(x: 25, y: 15.3))
            path.line(to: NSPoint(x: 25, y: 8))
            path.curve(to: NSPoint(x: 23, y: 6), controlPoint1: NSPoint(x: 25, y: 6.7), controlPoint2: NSPoint(x: 24.3, y: 6))
            path.line(to: NSPoint(x: 19, y: 6))
            path.move(to: NSPoint(x: 21, y: 6))
            path.line(to: NSPoint(x: 21, y: 3))
            path.move(to: NSPoint(x: 18, y: 3))
            path.line(to: NSPoint(x: 24, y: 3))
            NSColor.black.setStroke()
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }
}

#if !DESKLINK_ICON_PREVIEW
struct DeskLinkMenu: View {
    @ObservedObject var model: AppModel
    @AppStorage(MacRole.key) private var role: MacRole?

    private var client: ClientController { model.client }
    private var receiver: ReceiverController { model.receiver }

    var body: some View {
        switch role {
        case .companion: companion
        case .main: main
        case nil: Text("DeskLink isn't set up yet")
        }
        Divider()
        if let offer = model.updater.offer, !model.updater.isBusy {
            // The window shows the progress, and the reason if it stops.
            Button(UpdateText.menu(offer, canInstall: model.updater.canInstall)) {
                model.showMainWindow()
                model.updater.act(on: offer)
            }
            .disabled(model.isSettling)
        }
        Button("Open DeskLink…") { model.showMainWindow() }
        Button("Quit DeskLink") { NSApp.terminate(nil) }
    }

    @ViewBuilder private var companion: some View {
        Text(companionStatus)
        if client.isActive {
            Button(client.inputPaused ? "Resume" : "Pause and Use This Mac  ⌘⌥⇧P") {
                if client.inputPaused { client.resumeInput() } else { client.pauseInput() }
            }
            if client.remotePower != .awake { Button("Wake the Main Mac") { client.wakeMainMac() } }
        }
        if client.isBusy {
            Button(client.isActive ? "Disconnect  ⌘⌥⇧X" : "Cancel  ⌘⌥⇧X") { client.disconnect() }
        } else {
            Button("Connect to \(client.savedMainMacName ?? "Main Mac")  ⌘⌥⇧X") { model.connectSavedClient() }
        }
        if !model.shortcutError.isEmpty { Text(model.shortcutError) }
        Divider()
        Toggle("Share Microphone", isOn: Binding(get: { client.microphoneEnabled }, set: { client.setMicrophoneEnabled($0) }))
        if client.microphoneEnabled {
            Toggle("Mute Microphone", isOn: Binding(get: { client.microphoneMuted }, set: { client.setMicrophoneMuted($0) }))
        }
        Toggle("Share Camera", isOn: Binding(get: { client.cameraEnabled }, set: { client.setCameraEnabled($0) }))
    }

    private var companionStatus: String {
        if client.isWakingMainMac { return "Waking the main Mac…" }
        switch client.status {
        case .idle: return "Not connected"
        case .connecting, .waitingForApproval: return "Connecting…"
        case .active: return client.inputPaused ? "Paused" : "Connected to \(client.savedMainMacName ?? "the main Mac")"
        case .sleeping: return "The main Mac is asleep"
        case .reconnecting: return "Reconnecting…"
        case .error: return "Couldn't connect"
        }
    }

    @ViewBuilder private var main: some View {
        switch receiver.status {
        case .active:
            Text("Connected to \(receiver.connectedDevice)")
            Button("Disconnect") { receiver.disconnect() }
            Toggle("Mute Companion's Microphone", isOn: Binding(
                get: { receiver.microphoneMuted }, set: { receiver.setMicrophoneMuted($0) }))
            Button("Find Pointer") { receiver.recoverCursor() }
        case .listening:
            Text("Waiting for the companion")
            if receiver.pairingPaused {
                Button("New Pairing Code") { receiver.renewPairingCode() }
            } else {
                Button("Copy Pairing Code: \(receiver.pairingCode)") { ReceiverView.copy(receiver.pairingCode) }
            }
            Button("Turn Off") { receiver.stop() }
        case .starting:
            Text("Waiting for the network…")
            Button("Turn Off") { receiver.stop() }
        case .stopped, .error:
            Text(receiver.status == .error ? "Couldn't turn on" : "Off")
            Button("Turn On") {
                model.permissions.refresh()
                guard model.permissions.accessibilityGranted, model.permissions.screenRecordingGranted else {
                    model.showMainWindow()
                    return
                }
                receiver.start()
            }
        }
    }

    static func openNotificationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") else { return }
        NSWorkspace.shared.open(url)
    }
}
#endif
