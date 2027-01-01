import SwiftUI

/// The main Mac: waits for the companion and uses what it lends.
struct ReceiverView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var controller: ReceiverController
    @ObservedObject private var permissions: PermissionCenter
    @State private var page = ControlPage.connection

    init(model: AppModel) {
        self.model = model
        _controller = ObservedObject(wrappedValue: model.receiver)
        _permissions = ObservedObject(wrappedValue: model.permissions)
    }

    private var isAllowed: Bool { permissions.accessibilityGranted && permissions.screenRecordingGranted }
    private var isOff: Bool { controller.status == .stopped || controller.status == .error }

    var body: some View {
        StatusHeader(symbol: symbol, tint: tint, title: title, detail: detail) {
            if controller.isActive {
                Button("Disconnect") { controller.disconnect() }
            } else if isOff {
                Button("Turn On") {
                    permissions.refresh()
                    controller.start()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isAllowed)
            } else {
                Button("Turn Off") { controller.stop() }
            }
        }
        PagePicker(selection: $page, pages: [.connection, .media, .settings])
        Form {
            switch page {
            case .media: media
            case .settings: SettingsPage(model: model)
            default: connection
            }
        }
        .formStyle(.grouped)
        .onAppear { controller.refreshMicrophoneDeviceStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            controller.refreshMicrophoneDeviceStatus()
            if controller.isActive { controller.refreshCamera() }
        }
    }

    @ViewBuilder private var connection: some View {
        if !isAllowed {
            Section("Permissions needed") {
                if !permissions.accessibilityGranted {
                    PermissionRow(title: PermissionCenter.accessibilityName,
                                  explanation: "To use the companion's keyboard and trackpad." + PermissionCenter.accessibilityHint,
                                  request: permissions.requestAccessibility, openSettings: permissions.openAccessibilitySettings)
                }
                if !permissions.screenRecordingGranted {
                    PermissionRow(title: "Screen Recording", explanation: "To show this Mac's extra display on the companion. Other displays aren't captured.",
                                  request: permissions.requestScreenRecording, openSettings: permissions.openScreenRecordingSettings)
                }
            }
        }
        if !controller.videoProblem.isEmpty {
            Section { Note(controller.videoProblem, isWarning: true) }
        }
        if controller.status == .listening {
            Section {
                HStack {
                    if controller.pairingPaused {
                        Text("Paused after \(ReceiverController.maximumWrongCodes) wrong codes")
                        Spacer()
                        Button("New Code") { controller.renewPairingCode() }
                    } else {
                        Text(controller.pairingCode)
                            .font(.system(size: 34, weight: .semibold, design: .monospaced))
                            .textSelection(.enabled)
                            .accessibilityLabel("Pairing code \(controller.pairingCode)")
                        Spacer()
                        Button("Copy") { Self.copy(controller.pairingCode) }
                    }
                }
            } header: {
                Text("Pairing code")
            } footer: {
                Note(controller.pairingPaused
                     ? "If it wasn't you, someone on your network may be trying to guess the code. Paired companions still connect."
                     : "On the companion Mac, open DeskLink, choose this Mac, and enter the code. Each companion needs it only once, and the code changes after each use.")
            }
        }
        Section {
            LabeledContent("Connect or disconnect", value: "⌘⌥⇧X")
            LabeledContent("Pause and use the companion itself", value: "⌘⌥⇧P")
        } header: {
            Text("Shortcuts on the companion")
        } footer: {
            Note("DeskLink turns on by itself when it opens. If you turn it off, it stays off until you turn it on again.")
        }
    }

    @ViewBuilder private var media: some View {
        Section {
            Text(controller.microphoneMessage).textSelection(.enabled)
            if controller.isActive {
                Toggle("Mute the companion's microphone", isOn: Binding(
                    get: { controller.microphoneMuted }, set: { controller.setMicrophoneMuted($0) }))
            }
            if controller.microphoneName != MicrophoneReceiver.expectedName {
                HStack {
                    Note((controller.microphoneName.isEmpty ? "Optional. Lets apps on this Mac use the companion's microphone." : "A new version is available.") + " Requires an administrator password and a restart.")
                    Button(controller.microphoneName.isEmpty ? "Install…" : "Update…") { MicrophoneInstaller.open() }
                        .disabled(controller.isActive)
                }
            }
        } header: {
            Text("Microphone")
        }
        Section {
            Text(controller.cameraMessage).textSelection(.enabled)
            if [.denied, .restricted].contains(CameraPermission.status) {
                Button("Open Camera Settings") { controller.openCameraSettings() }
            }
        } header: {
            Text("Camera")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Note("Apps on this Mac see the companion's camera through a virtual camera, installed separately: TetherCam, or OBS in its absence. It doesn't need to be open. WhatsApp works only with TetherCam.")
                Link("Get TetherCam", destination: URL(string: "https://github.com/Kanevry/tethercam/releases")!).font(.caption)
            }
        }
    }

    static func copy(_ code: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
    }

    private var title: String {
        switch controller.status {
        case .stopped: return isAllowed ? "Off" : "Permissions needed"
        case .starting: return "Turning on…"
        case .listening: return "Ready"
        case .active: return "Connected to \(controller.connectedDevice)"
        case .error: return "Couldn't turn on"
        }
    }

    private var detail: String {
        isOff && !isAllowed ? "Allow them below, then turn DeskLink on." : controller.statusMessage
    }

    private var symbol: String {
        switch controller.status {
        case .active: return "link"
        case .error: return "exclamationmark.triangle.fill"
        case .stopped: return "power"
        default: return "desktopcomputer"
        }
    }

    private var tint: Color {
        switch controller.status {
        case .active: return .green
        case .error: return .red
        case .stopped: return .secondary
        default: return .accentColor
        }
    }
}
