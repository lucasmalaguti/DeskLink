import SwiftUI

/// The companion: chooses the main Mac and what this Mac lends to it.
struct ClientView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var controller: ClientController
    @ObservedObject private var permissions: PermissionCenter
    @ObservedObject private var discovery: ReceiverDiscovery

    @AppStorage("useManualHost") private var useManualHost = false
    @AppStorage("lastManualHost") private var host = ""
    @AppStorage(ClientPreferences.cableQualityKey) private var cableQuality = VideoQualityProfile.balanced
    @AppStorage(ClientPreferences.wifiQualityKey) private var wifiQuality = VideoQualityProfile.wifi
    @AppStorage(ClientPreferences.sharpImageKey) private var sharpImage = false
    @AppStorage(ClientPreferences.wifiWithoutCableKey) private var wifiWithoutCable = true
    @State private var page = ControlPage.connection
    @State private var selectedReceiverID = ""
    @State private var pairingCode = ""
    @State private var wantsNewCode = false
    @State private var detectedDisplay = DisplayRequest.currentCompanionDisplay(quality: .balanced)

    private static let addressChoice = "address"

    init(model: AppModel) {
        self.model = model
        _controller = ObservedObject(wrappedValue: model.client)
        _permissions = ObservedObject(wrappedValue: model.permissions)
        _discovery = ObservedObject(wrappedValue: model.client.discovery)
    }

    private var selectedReceiver: DiscoveredReceiver? { discovery.receivers.first { $0.id == selectedReceiverID } }
    private var isWiFiSelected: Bool { !useManualHost && selectedReceiver?.isWiFi == true }
    /// Each kind of route keeps its own profile.
    private var videoQuality: VideoQualityProfile { isWiFiSelected ? wifiQuality : cableQuality }
    private var isAllowed: Bool { permissions.inputMonitoringGranted && permissions.accessibilityGranted }
    private var address: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasChoice: Bool { useManualHost ? !address.isEmpty : selectedReceiver != nil }
    private var isPaired: Bool {
        guard let alias = useManualHost ? address.lowercased() : selectedReceiver?.pairingIdentity else { return false }
        return PairingStore.isPaired(with: alias)
    }
    /// The main Mac may have removed the access since then: after an error, offer the code again.
    private var showsCode: Bool { hasChoice && (!isPaired || wantsNewCode || controller.status == .error) }
    /// The saved main Mac is not announced, most likely because it is asleep.
    private var canWake: Bool { !useManualHost && selectedReceiver == nil && controller.canWakeSavedReceiver }

    var body: some View {
        StatusHeader(symbol: symbol, tint: tint, title: title, detail: detail) { actions }
        PagePicker(selection: $page, pages: [.connection, .display, .media, .settings])
        Form {
            switch page {
            case .connection: connection
            case .display: display
            case .media: media
            case .settings: SettingsPage(model: model)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            refreshDetectedDisplay()
            refreshPermissions()
            selectSavedRoute()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshPermissions() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in refreshDetectedDisplay() }
        .onChange(of: cableQuality) { _ in refreshDetectedDisplay() }
        .onChange(of: sharpImage) { _ in refreshDetectedDisplay() }
        .onChange(of: discovery.receivers.map(\.id)) { _ in selectSavedRoute() }
        .onChange(of: controller.isBusy) { _ in selectSavedRoute() }
        .onChange(of: wifiWithoutCable) { _ in selectSavedRoute() }
        .onChange(of: selectedReceiverID) { _ in
            if let receiver = selectedReceiver, !controller.isInsteadOfSavedCable(receiver) {
                ClientPreferences().rememberReceiver(identity: receiver.pairingIdentity, interfaceName: receiver.interfaceName, isWiFi: receiver.isWiFi)
            }
        }
        .onChange(of: pairingCode) { newValue in
            let digits = String(newValue.filter(\.isNumber).prefix(6))
            if digits != newValue { pairingCode = digits }
        }
        .onChange(of: controller.status) { status in
            if status == .active { pairingCode = ""; wantsNewCode = false }
        }
        .onChange(of: controller.completedPairings) { _ in pairingCode = ""; wantsNewCode = false }
    }

    // MARK: Header

    @ViewBuilder private var actions: some View {
        if controller.isActive {
            if controller.inputPaused {
                Button("Resume") { controller.resumeInput() }.buttonStyle(.borderedProminent)
            }
            Button("Disconnect") { controller.disconnect() }
        } else if controller.isBusy {
            ProgressView().controlSize(.small)
            Button("Cancel") { controller.disconnect() }
        } else if canWake {
            Button("Wake and Connect") {
                permissions.refresh()
                controller.connectUsingSavedPreferences()
            }
            .buttonStyle(.borderedProminent)
            .disabled(!isAllowed)
        } else {
            Button("Connect") { connect() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!isAllowed || !hasChoice || (!isPaired && pairingCode.count < 6))
        }
    }

    private var title: String {
        if controller.isWakingMainMac { return "Waking \(mainMacName)…" }
        switch controller.status {
        case .idle:
            if !isAllowed { return "Permissions needed" }
            if hasChoice { return isPaired ? "Ready to connect" : "Pair with \(mainMacName)" }
            return canWake ? "\(mainMacName) is asleep" : "Not connected"
        case .connecting: return "Connecting…"
        case .waitingForApproval: return "Pairing…"
        case .active: return controller.inputPaused ? "Paused" : "Connected to \(mainMacName)"
        case .sleeping: return "\(mainMacName) is asleep"
        case .reconnecting: return "Reconnecting…"
        case .error: return "Couldn't connect"
        }
    }

    private var detail: String {
        guard controller.status == .idle else { return controller.statusMessage }
        if !isAllowed { return "Allow them below to start using DeskLink." }
        if useManualHost { return address.isEmpty ? "Enter your main Mac's address." : isPaired ? address : "Enter the code shown on your main Mac." }
        if let receiver = selectedReceiver {
            return isPaired ? label(receiver) : "Enter the code shown on that Mac."
        }
        if canWake { return "DeskLink can wake it over the network." }
        return ClientPreferences().hasSavedReceiver
            ? "\(mainMacName) isn't available. Check the cable and that DeskLink is open on it."
            : "Open DeskLink on your main Mac. It appears here by itself."
    }

    private var mainMacName: String {
        if useManualHost, !address.isEmpty { return address }
        return selectedReceiver?.displayName ?? controller.savedMainMacName ?? "your main Mac"
    }

    private var symbol: String {
        switch controller.status {
        case .error: return "exclamationmark.triangle.fill"
        case .active: return controller.inputPaused ? "pause.fill" : "link"
        case .sleeping: return "moon.fill"
        default: return canWake && !controller.isBusy ? "moon.fill" : "laptopcomputer"
        }
    }

    private var tint: Color {
        switch controller.status {
        case .error: return .red
        case .active: return controller.inputPaused ? .orange : .green
        default: return .accentColor
        }
    }

    // MARK: Connection

    @ViewBuilder private var connection: some View {
        if !isAllowed {
            Section("Permissions needed") {
                if !permissions.inputMonitoringGranted {
                    PermissionRow(title: "Input Monitoring", explanation: "To send this Mac's keyboard and trackpad to the main Mac.",
                                  request: permissions.requestInputMonitoring, openSettings: permissions.openInputMonitoringSettings)
                }
                if !permissions.accessibilityGranted {
                    PermissionRow(title: PermissionCenter.accessibilityName,
                                  explanation: "So they don't also control this Mac during a session." + PermissionCenter.accessibilityHint,
                                  request: permissions.requestAccessibility, openSettings: permissions.openAccessibilitySettings)
                }
            }
        }
        if controller.isActive { session } else { mainMac }
        Section {
            Toggle(isOn: $wifiWithoutCable) {
                Text("Use Wi‑Fi when the cable is unplugged")
                Text("DeskLink returns to the cable a few seconds after you plug it in again.")
            }
        }
        Section {
            LabeledContent("Connect or disconnect", value: "⌘⌥⇧X")
            LabeledContent("Pause and use this Mac", value: "⌘⌥⇧P")
            if !model.shortcutError.isEmpty { Note(model.shortcutError, isWarning: true) }
        } header: {
            Text("Keyboard shortcuts")
        } footer: {
            Note("They work even when this window is closed.")
        }
    }

    private var session: some View {
        Section("Session") {
            LabeledContent("Connected over", value: NetworkSupport.plainName(controller.connectionPath) + (controller.usesWiFiInsteadOfCable ? ", until the cable is back" : ""))
            LabeledContent("Video quality", value: controller.quality.title)
            if !controller.videoErrorMessage.isEmpty { Note(controller.videoErrorMessage, isWarning: true) }
            if !controller.pairingMessage.isEmpty { Note(controller.pairingMessage, isWarning: true) }
        }
    }

    private var mainMac: some View {
        Section("Main Mac") {
            Picker("Connect to", selection: Binding(
                get: { useManualHost ? Self.addressChoice : selectedReceiverID },
                set: { choice in
                    useManualHost = choice == Self.addressChoice
                    if !useManualHost { selectedReceiverID = choice }
                })) {
                if selectedReceiver == nil { Text(discovery.receivers.isEmpty ? "Searching…" : "Choose…").tag("") }
                ForEach(discovery.receivers) { Text(label($0)).tag($0.id) }
                Divider()
                Text("Enter an address…").tag(Self.addressChoice)
            }
            if useManualHost {
                TextField("Address", text: $host, prompt: Text("IP address or name"))
            } else if discovery.receivers.isEmpty {
                Note(discovery.errorMessage ?? "If your main Mac doesn't appear, allow DeskLink in System Settings → Privacy & Security → Local Network on both Macs.",
                     isWarning: discovery.errorMessage != nil)
            } else if selectedReceiver.map(controller.isInsteadOfSavedCable) == true {
                Note("The cable isn't connected, so DeskLink will use Wi‑Fi for now.")
            }
            if showsCode {
                TextField("Pairing code", text: $pairingCode, prompt: Text("6 digits"))
                    .font(.body.monospacedDigit())
                if isPaired { Note("Needed only if the main Mac no longer recognizes this one. Otherwise, leave it empty.") }
            } else if isPaired {
                LabeledContent("Paired") { Button("Enter a New Code…") { wantsNewCode = true } }
            }
        }
        .disabled(controller.isBusy)
    }

    // MARK: Display

    @ViewBuilder private var display: some View {
        Section {
            qualityPicker("Over a cable", $cableQuality, suited: { !$0.isForWiFi })
            qualityPicker("Over Wi‑Fi", $wifiQuality, suited: \.isForWiFi)
            if !wifiQuality.isForWiFi { Note("This quality is meant for a cable. Over Wi‑Fi, the image and the pointer may stutter.", isWarning: true) }
        } header: {
            Text("Video quality")
        } footer: {
            if controller.isBusy { Note("Disconnect to change these settings.") }
        }
        .disabled(controller.isBusy)
        Section {
            Toggle(isOn: $sharpImage) {
                Text("Full-resolution image")
                Text("Sharper text and windows at the same size, over a cable. The display flickers when a session starts and ends.")
            }
            .disabled(controller.isBusy || cableQuality.isForWiFi)
            if sharpImage && !cableQuality.isForWiFi && !detectedDisplay.isSharp {
                Note("No effect now: this display is already using all of its pixels.")
            }
            LabeledContent("This display", value: detectedDisplay.summary)
        }
    }

    private func qualityPicker(_ title: String, _ selection: Binding<VideoQualityProfile>, suited: @escaping (VideoQualityProfile) -> Bool) -> some View {
        Picker(selection: selection) {
            ForEach(VideoQualityProfile.allCases.filter(suited)) { Text($0.title).tag($0) }
            Divider()
            ForEach(VideoQualityProfile.allCases.filter { !suited($0) }) { Text($0.title).tag($0) }
        } label: {
            Text(title)
            Text(selection.wrappedValue.detail)
        }
    }

    // MARK: Microphone and camera

    @ViewBuilder private var media: some View {
        Section("Microphone") {
            Toggle(isOn: Binding(get: { controller.microphoneEnabled }, set: { controller.setMicrophoneEnabled($0) })) {
                Text("Share this Mac's microphone")
                Text(controller.microphoneEnabled ? controller.microphoneMessage : "Uses the input chosen in System Settings → Sound.")
            }
            if controller.microphoneEnabled {
                switch controller.microphonePermission {
                case .authorized:
                    Toggle("Mute", isOn: Binding(get: { controller.microphoneMuted }, set: { controller.setMicrophoneMuted($0) }))
                case .notDetermined: Button("Allow Microphone…") { controller.requestMicrophonePermission() }
                default: Button("Open Microphone Settings") { controller.openMicrophoneSettings() }
                }
            }
        }
        Section {
            Toggle(isOn: Binding(get: { controller.cameraEnabled }, set: { controller.setCameraEnabled($0) })) {
                Text("Share this Mac's camera")
                Text(controller.cameraEnabled ? controller.cameraMessage : "Requires a virtual camera on the main Mac.")
            }
            if controller.cameraEnabled {
                switch controller.cameraPermission {
                case .authorized: EmptyView()
                case .notDetermined: Button("Allow Camera…") { controller.requestCameraPermission() }
                default: Button("Open Camera Settings") { controller.openCameraSettings() }
                }
            }
        } header: {
            Text("Camera")
        } footer: {
            Note("The camera turns on only while an app on the main Mac is using it, with its green light on. Pausing or ending the session turns it off at once. Nothing is recorded.")
        }
    }

    // MARK: Actions

    /// Always the saved choice, or the Wi-Fi which takes its place while the cable is missing.
    private func selectSavedRoute() {
        guard !controller.isBusy else { return }
        let preferences = ClientPreferences(), receivers = discovery.receivers
        guard preferences.hasSavedReceiver else {
            if selectedReceiver == nil { selectedReceiverID = receivers.first?.id ?? "" }
            return
        }
        let saved = receivers.first { preferences.matches(receiverIdentity: $0.pairingIdentity, interfaceName: $0.interfaceName) }
        selectedReceiverID = (saved ?? controller.wifiInsteadOfSavedCable)?.id ?? ""
    }

    private func label(_ receiver: DiscoveredReceiver) -> String {
        let label = { (receiver: DiscoveredReceiver) in "\(receiver.displayName) — \(NetworkSupport.plainName(receiver.routeDescription))" }
        let isUnique = discovery.receivers.filter { label($0) == label(receiver) }.count == 1
        return isUnique ? label(receiver) : "\(receiver.displayName) — \(receiver.routeDescription)"
    }

    private func refreshDetectedDisplay() {
        detectedDisplay = DisplayRequest.currentCompanionDisplay(quality: cableQuality, sharp: sharpImage)
    }

    private func refreshPermissions() {
        controller.refreshMicrophonePermission()
        controller.refreshCameraPermission()
    }

    private func connect() {
        permissions.refresh()
        if useManualHost {
            controller.connect(host: host, pairingCode: pairingCode, quality: videoQuality)
        } else if let receiver = selectedReceiver {
            controller.connect(to: receiver, pairingCode: pairingCode, quality: videoQuality)
        }
    }
}
