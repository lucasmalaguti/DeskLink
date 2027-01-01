import Combine
import Foundation
import ServiceManagement

/// Opens DeskLink when the user signs in to the main Mac, whose only keyboard may be
/// the companion. macOS owns this setting and the user can also change it in System
/// Settings, so the state is always read back and never assumed.
final class LoginItem: ObservableObject {
    struct Service {
        var status: () -> SMAppService.Status
        var register: () throws -> Void
        var unregister: () throws -> Void

        static let mainApp = Service(
            status: { SMAppService.mainApp.status },
            register: { try SMAppService.mainApp.register() },
            unregister: { try SMAppService.mainApp.unregister() })
    }

    @Published private(set) var isEnabled = false
    @Published private(set) var needsApproval = false
    @Published private(set) var errorMessage = ""

    private static let decidedKey = "desklinkLoginItemDecided"
    private let service: Service
    private let defaults: UserDefaults
    private let isInstalled: Bool

    init(service: Service = .mainApp, defaults: UserDefaults = .standard,
         bundlePath: String = Bundle.main.bundlePath) {
        self.service = service
        self.defaults = defaults
        // A copy being tried out elsewhere must not become what opens at login.
        isInstalled = bundlePath.hasPrefix("/Applications/")
    }

    func refresh() {
        let status = service.status()
        isEnabled = status == .enabled
        needsApproval = status == .requiresApproval
    }

    /// Turned on by itself a single time. Whatever the user chooses later, here or
    /// in System Settings, is never undone by opening or updating the app.
    func enableOnce() {
        refresh()
        if isInstalled, !defaults.bool(forKey: Self.decidedKey), !isEnabled, !needsApproval { setEnabled(true) }
        if isEnabled || needsApproval { defaults.set(true, forKey: Self.decidedKey) }
        DeskLinkLogger.shared.info("Open at login: \(isEnabled ? "on" : needsApproval ? "turned off in System Settings" : "off").")
    }

    func setEnabled(_ enabled: Bool) {
        errorMessage = ""
        do {
            if enabled { try service.register() } else { try service.unregister() }
            defaults.set(true, forKey: Self.decidedKey)
        } catch {
            errorMessage = "The login setting couldn't be changed: \(error.localizedDescription)"
        }
        refresh()
        // macOS reports an error for what is already so, or waits for the user.
        if isEnabled == enabled || (enabled && needsApproval) { errorMessage = "" }
        if !errorMessage.isEmpty { DeskLinkLogger.shared.warning(errorMessage) }
    }

    static func openSettings() { SMAppService.openSystemSettingsLoginItems() }
}
