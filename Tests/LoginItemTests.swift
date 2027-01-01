import Foundation
import ServiceManagement

/// A fake macOS: nothing is registered on this Mac.
func runLoginItemTests() {
    struct Refused: Error {}
    final class System {
        var status = SMAppService.Status.notRegistered
        var refuses = false
        var registrations = 0
        var service: LoginItem.Service {
            .init(status: { self.status },
                  register: {
                      self.registrations += 1
                      if self.refuses || self.status == .requiresApproval { throw Refused() }
                      self.status = .enabled
                  },
                  unregister: {
                      if self.status != .enabled { throw Refused() }
                      self.status = .notRegistered
                  })
        }
    }
    let suite = "DeskLink.LoginItemTest.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let system = System()
    func item(_ path: String = "/Applications/DeskLink.app") -> LoginItem {
        LoginItem(service: system.service, defaults: defaults, bundlePath: path)
    }

    item("/private/tmp/build/DeskLink.app").enableOnce()
    check(system.registrations == 0, "A copy outside Applications never opens at login")

    system.refuses = true
    var login = item(); login.enableOnce()
    check(!login.isEnabled && !login.errorMessage.isEmpty, "A refused registration is reported, not assumed")
    system.refuses = false
    login = item(); login.enableOnce()
    check(login.isEnabled && login.errorMessage.isEmpty && system.registrations == 2, "The main Mac opens DeskLink at login, retrying after a failure")

    item().enableOnce()
    check(system.registrations == 2, "Later launches do not register again")
    login.setEnabled(false)
    check(!login.isEnabled && login.errorMessage.isEmpty, "The user can turn it off in the app")
    login = item(); login.enableOnce()
    check(!login.isEnabled && system.registrations == 2, "Turning it off survives reopening and updating the app")
    login.setEnabled(false)
    check(login.errorMessage.isEmpty, "Turning off what is already off is not an error")
    login.setEnabled(true)
    check(login.isEnabled, "The user can turn it on again")

    system.status = .requiresApproval // Switched off in System Settings.
    defaults.removePersistentDomain(forName: suite)
    login = item(); login.enableOnce()
    check(!login.isEnabled && login.needsApproval && system.registrations == 3, "A choice made in System Settings is respected")
    login.setEnabled(true)
    check(login.needsApproval && login.errorMessage.isEmpty, "Turning it on then asks for approval in System Settings")
}
