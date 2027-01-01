import AppKit
import Combine
import SwiftUI

// This executable links the production AppModel/lifecycle with inert controllers:
// it exercises real AppKit windows, without capture, network, permissions or sleep.
final class PermissionCenter {
    private(set) var refreshCount = 0
    static var screenRecording = true
    var accessibilityGranted = true
    var inputMonitoringGranted = true
    var screenRecordingGranted: Bool { Self.screenRecording }
    func refresh() { refreshCount += 1 }
}

final class ClientController: ObservableObject {
    enum Status { case idle, connecting, active, sleeping, error }
    @Published var status: Status = .idle
    @Published var inputPaused = false
    @Published var isWakingMainMac = false
    private(set) var discoveryStarted = false
    private(set) var didShutdown = false
    var connectCount = 0
    var disconnectCount = 0
    var failSavedConnection = false
    var isInputCaptured = false
    var isActive: Bool { status == .active || status == .sleeping }
    var isBusy: Bool { status == .connecting || isActive }
    var otherVersion: AppVersion?
    var onUpdateMessage: ((UpdateMessage) -> Void)?
    var sent: [UpdateMessage] = []
    func send(_ message: UpdateMessage) { sent.append(message) }
    func startDiscovery() { discoveryStarted = true }
    func pauseInput() { isInputCaptured = false; inputPaused = true }
    func connectUsingSavedPreferences() {
        connectCount += 1
        status = failSavedConnection ? .error : .connecting
    }
    func disconnect() { disconnectCount += 1; isInputCaptured = false; inputPaused = false; status = .idle }
    func shutdown() { didShutdown = true }
}

final class ReceiverController: ObservableObject {
    enum Status { case stopped, listening, active, error }
    @Published var status: Status = .stopped
    var onRunChoice: ((Bool) -> Void)?
    static var failStart = false
    var isActive: Bool { status == .active }
    var otherVersion: AppVersion?
    var onUpdateMessage: ((UpdateMessage) -> Void)?
    var sent: [UpdateMessage] = []
    func send(_ message: UpdateMessage) { sent.append(message) }
    private(set) var didShutdown = false
    private(set) var startCount = 0
    private(set) var startedByItself = false
    func start(automatically: Bool = false) { startCount += 1; startedByItself = automatically; onRunChoice?(true); status = Self.failStart ? .error : .listening }
    func stop() { onRunChoice?(false); status = .stopped }
    func shutdown() { didShutdown = true }
}

final class FailureGuard {
    static weak var current: FailureGuard?
    private(set) var isGuarding = false
    init() { Self.current = self }
    func start() { isGuarding = true }
    func stop() { isGuarding = false }
}

final class LoginItem {
    static var requests = 0
    init(defaults: UserDefaults) {}
    func enableOnce() { Self.requests += 1 }
}

final class AppRelocation {
    static var current = AppRelocation()
    var onChange: (() -> Void)?
    private(set) var observing = false
    func observe() { observing = true }
}

final class DeskLinkLogger {
    static let shared = DeskLinkLogger()
    static var isHelper = false
    static let appVersion = "0.9.0"
    func info(_ text: String) {}
    func warning(_ text: String) {}
    func error(_ text: String) {}
    func flush() {}
}

final class SessionShortcut {
    static weak var latest: SessionShortcut?
    var onAction: (() -> Void)?
    var onRegistrationChanged: ((Int32) -> Void)?
    private(set) var enabled = false
    init() { Self.latest = self }
    func setEnabled(_ value: Bool) { enabled = value }
    func stop() { enabled = false }
}

/// The tests have no keys, and never touch Keychain.
enum PairingStore {
    static func keep(_ keys: [String: Data]) -> Bool { fatalError("Keychain") }
    static func allKeys(isMainMac: Bool) -> [String: Data]? { fatalError("Keychain") }
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    var body: some View { Text("DeskLink control-window integration test") }
}

@main
enum MenuModeIntegration {
    static func main() {
        _ = NSApplication.shared
        Timer.scheduledTimer(withTimeInterval: 0.01, repeats: false) { _ in
            runChecks()
            exit(0)
        }
        NSApp.run()
    }

    private static func runChecks() {
        let suite = "DeskLink.MenuModeTest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "desklinkMenuBarOnly")
        defaults.set(MacRole.companion.rawValue, forKey: MacRole.key)
        let model = AppModel(defaults: defaults)
        let shortcut = SessionShortcut.latest!
        model.launch()
        check(shortcut.enabled, "client registers shortcut without a control window")
        check(controlWindows.isEmpty, "menu-only launch creates no control window")
        check(model.client.discoveryStarted, "discovery starts without a control window")
        check(NSApp.activationPolicy() == .accessory, "menu-only launch omits Dock icon")

        let videoWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 80, height: 80),
                                   styleMask: [.borderless], backing: .buffered, defer: false)
        videoWindow.title = "DeskLink fake video (no capture)"
        videoWindow.isReleasedWhenClosed = false
        videoWindow.orderFrontRegardless()

        model.showMainWindow()
        check(controlWindows.count == 1 && controlWindows[0].isVisible, "menu opens controls on demand")
        model.menuBarOnly = true
        check(!controlWindows[0].isVisible, "menu-only button hides controls")
        check(videoWindow.isVisible, "menu-only button leaves video visible")
        check(defaults.bool(forKey: "desklinkMenuBarOnly"), "mode is persisted")

        model.menuBarOnly = false
        check(NSApp.activationPolicy() == .regular && controlWindows[0].isVisible,
              "normal mode restores Dock and controls")
        check(!defaults.bool(forKey: "desklinkMenuBarOnly"), "normal mode is persisted")
        controlWindows[0].close()
        model.showMainWindow()
        check(controlWindows.count == 1 && controlWindows[0].isVisible,
              "closed control window can be reopened without duplication")

        model.client.isInputCaptured = true
        model.client.status = .active
        pump()
        check(!shortcut.enabled, "dedicated capture exclusively owns the escape chord")
        check(!controlWindows[0].isVisible && videoWindow.isVisible,
              "dedicated session hides only controls")
        model.showMainWindow()
        pump()
        check(model.client.inputPaused && controlWindows[0].isVisible,
              "opening controls explicitly pauses remote input")
        check(shortcut.enabled, "paused client uses global shortcut")
        model.client.isInputCaptured = true
        model.client.inputPaused = false
        pump()
        check(!controlWindows[0].isVisible && videoWindow.isVisible,
              "resuming remote input hides only controls")
        check(!shortcut.enabled, "resuming releases the global registration")

        model.client.isInputCaptured = false
        model.client.status = .idle
        model.menuBarOnly = true
        shortcut.onAction?()
        check(model.client.connectCount == 1 && model.client.status == .connecting,
              "idle shortcut connects using saved preferences")
        check(!controlWindows[0].isVisible, "shortcut connection needs no control window")
        shortcut.onAction?()
        check(model.client.disconnectCount == 1 && model.client.status == .idle,
              "shortcut during handshake cancels connection")
        model.client.status = .active
        model.client.inputPaused = true
        shortcut.onAction?()
        check(model.client.disconnectCount == 2, "shortcut disconnects a paused session")

        defaults.set(MacRole.main.rawValue, forKey: MacRole.key)
        model.refreshSessionShortcut()
        check(!shortcut.enabled, "receiver role never registers the client shortcut")
        shortcut.onAction?()
        check(model.client.connectCount == 1, "queued action cannot connect in receiver role")
        defaults.set(MacRole.companion.rawValue, forKey: MacRole.key)
        model.refreshSessionShortcut()
        check(shortcut.enabled, "switching back to client restores shortcut")
        model.receiver.status = .active
        pump()
        check(!shortcut.enabled, "active receiver also blocks client shortcut")
        shortcut.onAction?()
        check(model.client.connectCount == 1, "active receiver cannot connect to itself")
        model.receiver.status = .stopped
        pump()

        model.permissions.inputMonitoringGranted = false
        shortcut.onAction?()
        check(model.client.connectCount == 1 && controlWindows[0].isVisible,
              "missing permission opens controls without attempting connection")
        model.permissions.inputMonitoringGranted = true
        model.menuBarOnly = true
        model.client.failSavedConnection = true
        shortcut.onAction?()
        check(model.client.status == .error && controlWindows[0].isVisible,
              "unavailable route or pairing error opens controls")

        controlWindows[0].orderOut(nil)
        model.client.status = .connecting
        model.client.isWakingMainMac = true
        pump()
        check(wakeNotice?.isVisible == true, "waking the main Mac from the menu or shortcut shows its progress")
        check(!controlWindows[0].isVisible, "waking does not flash the settings window")
        check(wakeNotice?.isKeyWindow == false && wakeNotice!.styleMask.contains(.nonactivatingPanel),
              "the notice does not take the keyboard")
        check(wakeNotice!.frame.width > 200 && wakeNotice!.frame.height > 40, "the notice has a readable size")
        check(shortcut.enabled, "shortcut can cancel while waking")
        model.client.isWakingMainMac = false
        model.client.isInputCaptured = true
        model.client.status = .active
        pump()
        check(wakeNotice?.isVisible == false && !controlWindows[0].isVisible, "nothing is left once the woken session is active")
        model.client.isWakingMainMac = true
        pump()
        check(wakeNotice?.isVisible == false && !controlWindows[0].isVisible, "the notice never covers captured input")
        model.client.isWakingMainMac = false
        model.client.isInputCaptured = false
        model.client.status = .connecting
        pump()
        model.client.isWakingMainMac = true
        pump()
        model.client.isWakingMainMac = false // The main Mac never answered.
        model.client.status = .error
        pump()
        check(wakeNotice?.isVisible == false && controlWindows[0].isVisible, "a failed wake opens the controls with the reason")
        controlWindows[0].orderOut(nil)
        model.client.status = .connecting
        model.client.isWakingMainMac = true
        pump()
        model.client.isWakingMainMac = false // Cancelled by the user.
        model.client.status = .idle
        pump()
        check(wakeNotice?.isVisible == false && !controlWindows[0].isVisible, "cancelling leaves nothing on screen")

        // Renamed while open: explain it, but never over a dedicated session.
        check(AppRelocation.current.observing && !model.appMoved, "launch watches for the app being moved")
        controlWindows[0].orderOut(nil)
        model.client.status = .active; model.client.isInputCaptured = true
        AppRelocation.current.onChange?()
        check(model.appMoved && !controlWindows[0].isVisible && model.client.isInputCaptured,
              "a move during a dedicated session is recorded without interrupting it")
        model.client.isInputCaptured = false; model.client.status = .idle
        AppRelocation.current.onChange?()
        check(controlWindows[0].isVisible, "otherwise the controls open with the explanation")

        check(model.receiver.startCount == 0 && LoginItem.requests == 0 && FailureGuard.current?.isGuarding != true,
              "the companion never starts a receiver nor opens at login by itself")
        checkReceiverLaunch(suite + ".receiver")
        checkFirstLaunch(suite + ".first")
        checkUpdates(suite + ".updates")

        // Relaunch by the installer.
        let resumeSuite = suite + ".resume", resumeDefaults = UserDefaults(suiteName: suite + ".resume")!
        defer { resumeDefaults.removePersistentDomain(forName: resumeSuite) }
        resumeDefaults.set(true, forKey: "desklinkMenuBarOnly")
        resumeDefaults.set(true, forKey: "desklinkResumeOnLaunch")
        resumeDefaults.set(MacRole.main.rawValue, forKey: MacRole.key)
        let mainMac = AppModel(defaults: resumeDefaults)
        mainMac.launch()
        check(mainMac.receiver.startCount == 1 && mainMac.client.connectCount == 0, "after an update the main Mac receiver comes back")
        mainMac.shutdown()
        resumeDefaults.set(MacRole.companion.rawValue, forKey: MacRole.key)
        let laptop = AppModel(defaults: resumeDefaults)
        laptop.launch()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 3.2))
        check(laptop.client.connectCount == 1 && laptop.receiver.startCount == 0, "after an update the companion resumes its saved connection")
        laptop.shutdown()

        let delegate = DeskLinkAppDelegate()
        check(!delegate.applicationShouldTerminateAfterLastWindowClosed(NSApp),
              "closing the last window does not terminate DeskLink")
        delegate.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        check(delegate.model.client.didShutdown && delegate.model.receiver.didShutdown,
              "termination cleans up both controllers even without controls")
        model.shutdown()
        shortcut.onAction?()
        check(!shortcut.enabled && model.client.connectCount == 2, "shutdown cancels shortcut and queued actions")
        videoWindow.close()
        controlWindows.forEach { $0.close() }
        print("PASS: \(checks) menu/shortcut integration checks")
    }

    /// Who takes part in an update, and what the buttons promise. See UpdateTests for the rest.
    private static func checkUpdates(_ suite: String) {
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let version = AppVersion("0.9.1")!
        let updater = Updater(current: AppVersion("0.9.0"), source: UpdateSource(repository: "http://127.0.0.1:1"), work: nil, defaults: defaults)
        let model = AppModel(defaults: defaults, updater: updater)
        check(updater.link() == nil && !updater.resumesSession() && updater.offer == nil, "without a session, an update is only about this Mac")
        model.client.otherVersion = version
        check(updater.link() == nil, "a session which has not started doesn't count")
        model.client.status = .sleeping
        check(updater.link() == nil, "nor one waiting for a sleeping main Mac")
        model.client.status = .active
        check(updater.link()?.isMainMac == true && updater.link()?.version == version && updater.resumesSession(), "the companion knows the main Mac, and resumes its session")
        check(updater.offer == .init(version: version, here: true, there: false), "a newer main Mac is a reason to update")
        model.client.onUpdateMessage?(.init(step: .prepare, version: "0.9.1"))
        check(model.client.sent == [.init(step: .failed, version: "0.9.1", problem: .notAllowed)], "messages reach the updater, and its answers leave")
        model.client.otherVersion = nil
        check(updater.link() == nil, "an older DeskLink on the other Mac is left alone")
        model.client.status = .idle
        model.receiver.otherVersion = AppVersion("0.8.9"); model.receiver.status = .active
        check(updater.link()?.isMainMac == false && !updater.resumesSession(), "the main Mac knows its companion")
        check(updater.offer == .init(version: AppVersion("0.9.0")!, here: false, there: true), "and can bring it to the same version")
        model.receiver.onUpdateMessage?(.init(step: .prepare, version: "0.9.0"))
        check(model.receiver.sent.last?.problem == .notNewer, "but is never brought back to an older one")
        let both = Updater.Offer(version: version, here: true, there: true), here = Updater.Offer(version: version, here: true, there: false)
        let there = Updater.Offer(version: version, here: false, there: true)
        check([both, here, there].map { UpdateText.button($0, canInstall: true) } == ["Update Both Macs", "Update", "Update the Other Mac"]
              && [both, here].allSatisfy { UpdateText.button($0, canInstall: false) == "Download" }, "each button says what it changes")
        check(UpdateText.menu(both, canInstall: true) == "Update Both Macs to 0.9.1…" && UpdateText.menu(both, canInstall: false) == "Download DeskLink 0.9.1…", "and so does the menu")
        check(Set([UpdateText.Session.none, .withOlderVersion, .ready].map { UpdateText.detail(here, canInstall: true, session: $0) }).count == 3, "what happens to the session is explained")
        model.client.status = .connecting
        check(model.isSettling, "an update waits for the connection in progress")
        model.client.status = .idle
        model.shutdown()
    }

    /// Nothing may run before the user says what this Mac is for.
    private static func checkFirstLaunch(_ suite: String) {
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "desklinkMenuBarOnly")
        let logins = LoginItem.requests, before = controlWindows.filter(\.isVisible).count
        let model = AppModel(defaults: defaults)
        let shortcut = SessionShortcut.latest!
        model.launch(); pump()
        check(controlWindows.filter(\.isVisible).count == before + 1, "a new installation opens its window, to ask for the role")
        check(model.receiver.startCount == 0 && !shortcut.enabled && LoginItem.requests == logins
              && FailureGuard.current?.isGuarding == false, "and starts nothing before the answer")
        shortcut.onAction?()
        check(model.client.connectCount == 0, "nor connects")
        PermissionCenter.screenRecording = false
        model.choose(.main)
        check(model.receiver.startCount == 0 && FailureGuard.current?.isGuarding == true, "the main Mac waits for its permissions")
        check(LoginItem.requests == logins + 1 && MacRole.stored(in: defaults) == .main, "the choice is saved, and it will open at login")
        PermissionCenter.screenRecording = true
        model.choose(.companion)
        check(model.receiver.startCount == 0 && shortcut.enabled && FailureGuard.current?.isGuarding == false,
              "the companion gets its shortcut and never a receiver")
        model.choose(.main)
        check(!model.receiver.startedByItself, "choosing the role is a person's request")
        check(model.receiver.startCount == 1 && model.receiver.status == .listening && !shortcut.enabled, "the main Mac turns on by itself")
        model.choose(.companion)
        check(model.receiver.status == .stopped && shortcut.enabled, "and turns off when it becomes the companion")
        model.choose(.main)
        check(model.receiver.startCount == 2, "the change itself does not count as turned off by the user")
        model.receiver.status = .active
        model.choose(.companion)
        check(MacRole.stored(in: defaults) == .main && model.receiver.status == .active, "nothing changes during a session")
        model.receiver.stop()
        model.choose(.companion); model.choose(.main)
        check(model.receiver.startCount == 2, "turned off by the user, it stays off")
        model.shutdown(); controlWindows.last { $0.isVisible }?.close()
    }

    /// The main Mac has no other keyboard to press Start after a restart.
    private static func checkReceiverLaunch(_ suite: String) {
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "desklinkMenuBarOnly")
        defaults.set(MacRole.main.rawValue, forKey: MacRole.key)
        let before = controlWindows.filter(\.isVisible).count
        func open() -> AppModel { let model = AppModel(defaults: defaults); model.launch(); pump(); return model }
        func opened() -> Bool { controlWindows.filter(\.isVisible).count > before }

        var mainMac = open()
        check(mainMac.receiver.startedByItself, "a launch is not: it gives nobody more pairing codes to try")
        check(mainMac.receiver.startCount == 1 && !opened(), "an ordinary launch starts the main Mac receiver, without windows")
        check(LoginItem.requests == 1, "the main Mac asks to be opened at login")
        check(FailureGuard.current?.isGuarding == true, "the main Mac is opened again after a failure")
        defaults.set(MacRole.companion.rawValue, forKey: MacRole.key); pump()
        check(FailureGuard.current?.isGuarding == false, "a Mac which becomes the client no longer is")
        defaults.set(MacRole.main.rawValue, forKey: MacRole.key); pump()
        check(FailureGuard.current?.isGuarding == true, "and is again when it returns to being the receiver")
        let guarding = FailureGuard.current
        mainMac.shutdown()
        check(guarding?.isGuarding == false, "quitting on purpose is not a failure")
        mainMac = open()
        check(mainMac.receiver.startCount == 1, "quitting does not count as stopping the receiver")
        mainMac.receiver.stop(); mainMac.shutdown()
        mainMac = open()
        check(mainMac.receiver.startCount == 0, "a receiver stopped by the user stays stopped")
        mainMac.shutdown()
        defaults.set(true, forKey: "desklinkResumeOnLaunch")
        mainMac = open()
        check(mainMac.receiver.startCount == 0, "an update respects a receiver stopped by the user")
        defaults.removeObject(forKey: "desklinkResumeOnLaunch")
        mainMac.receiver.start(); mainMac.shutdown()
        mainMac = open()
        check(mainMac.receiver.startCount == 1, "starting it again restores the automatic start")
        mainMac.shutdown()
        PermissionCenter.screenRecording = false
        mainMac = open()
        check(mainMac.receiver.startCount == 0 && opened(), "a missing permission opens the controls instead")
        mainMac.shutdown(); controlWindows.last { $0.isVisible }?.close()
        PermissionCenter.screenRecording = true
        ReceiverController.failStart = true
        mainMac = open()
        check(mainMac.receiver.startCount == 1 && opened(), "a failed automatic start opens the controls")
        mainMac.shutdown(); controlWindows.last { $0.isVisible }?.close()
        ReceiverController.failStart = false
    }

    private static var wakeNotice: NSWindow? { NSApp.windows.first { $0.title == WakePanel.title } }
    private static var controlWindows: [NSWindow] { NSApp.windows.filter { $0.title == "DeskLink" } }
    private static var checks = 0
    private static func pump() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }
    private static func check(_ condition: Bool, _ label: String) {
        guard condition else { fputs("FAIL: \(label)\n", stderr); exit(1) }
        checks += 1
        print("PASS: \(label)")
    }
}
