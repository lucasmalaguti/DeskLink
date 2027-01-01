import SwiftUI

struct ContentView: View {
    @ObservedObject var model: AppModel
    @AppStorage(MacRole.key) private var role: MacRole?

    var body: some View {
        VStack(spacing: 0) {
            if model.appMoved {
                HStack {
                    Note("DeskLink was moved or updated while it was open. Quit and open it again to keep screen sharing working.", isWarning: true)
                    Button("Quit DeskLink") { NSApp.terminate(nil) }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(.orange.opacity(0.1))
            }
            UpdateBanner(updater: model.updater, isSettling: model.isSettling, hasSession: model.client.status == .active || model.receiver.status == .active)
            switch role {
            case .main: ReceiverView(model: model)
            case .companion: ClientView(model: model)
            case nil: WelcomeView(choose: model.choose)
            }
        }
        .frame(minWidth: 520, minHeight: 480)
        .onAppear {
            model.permissions.refresh()
            model.client.startDiscovery()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.permissions.refresh()
        }
    }
}
