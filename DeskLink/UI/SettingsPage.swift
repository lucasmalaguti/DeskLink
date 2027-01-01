import SwiftUI

/// What is chosen once and then forgotten. Shared by both roles.
struct SettingsPage: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var loginItem: LoginItem
    @AppStorage(MacRole.key) private var role: MacRole?
    @AppStorage(NetworkSupport.peerToPeerKey) private var peerToPeer = false
    @State private var confirmsForgetting = false

    init(model: AppModel) {
        self.model = model
        _loginItem = ObservedObject(wrappedValue: model.loginItem)
    }

    private var isMain: Bool { role == .main }
    private var isInUse: Bool { model.client.isBusy || model.receiver.isActive }

    var body: some View {
        Section {
            Picker("Use this Mac as", selection: Binding(get: { role }, set: { if let chosen = $0 { model.choose(chosen) } })) {
                ForEach(MacRole.allCases) { Text($0.title).tag(Optional($0)) }
            }
            .disabled(isInUse)
        } footer: {
            Note(isInUse ? "Disconnect to change this." : role?.explanation ?? "")
        }

        Section("General") {
            Toggle("Open at login", isOn: Binding(get: { loginItem.isEnabled }, set: { loginItem.setEnabled($0) }))
            if loginItem.needsApproval {
                HStack {
                    Note("Turned off in System Settings → Login Items.", isWarning: true)
                    Button("Open Settings") { LoginItem.openSettings() }
                }
            } else if !loginItem.errorMessage.isEmpty {
                Note(loginItem.errorMessage, isWarning: true)
            }
            Toggle(isOn: $model.menuBarOnly) {
                Text("Show only in the menu bar")
                Text("Hides the Dock icon and closes this window.")
            }
        }

        Section("Network") {
            Toggle(isOn: $peerToPeer) {
                Text("Connect without a router")
                Text("Only for Macs that aren't on the same network. Turn it on in both. The pointer may stutter over Wi‑Fi while it's on.")
            }
            .disabled(isInUse)
            .onChange(of: peerToPeer) { _ in
                model.client.restartDiscovery()
                model.receiver.restartAdvertising()
            }
        }

        Section("Notifications") {
            HStack {
                Note("macOS may hide notifications during a session. To see them, allow notifications while mirroring or sharing the display.")
                Button("Open Settings") { DeskLinkMenu.openNotificationSettings() }
            }
        }

        Section {
            HStack {
                Text(isMain ? "Paired companions" : "Paired main Macs")
                Spacer()
                Button(isMain ? "Remove Access…" : "Forget…") { confirmsForgetting = true }
                    .disabled(isMain ? model.receiver.isActive || model.receiver.status == .stopped : model.client.isBusy)
            }
            .confirmationDialog(isMain ? "Remove access for every paired companion?" : "Forget every paired main Mac?",
                                isPresented: $confirmsForgetting) {
                Button(isMain ? "Remove Access" : "Forget", role: .destructive) {
                    if isMain { model.receiver.forgetPairings() } else { PairingStore.forgetReceivers() }
                }
            } message: {
                Text("You'll need the pairing code to connect again.")
            }
            HStack {
                Text("Version \(DeskLinkLogger.appVersion)").foregroundStyle(.secondary)
                Spacer()
                Button("Show Logs in Finder") { DeskLinkLogger.revealLogFile() }
            }
        }
        .onAppear { loginItem.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginItem.refresh()
        }
    }
}
