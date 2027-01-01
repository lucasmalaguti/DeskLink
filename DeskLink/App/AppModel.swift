import AppKit
import Combine
import Foundation
import SwiftUI

final class AppModel: ObservableObject {
    let permissions = PermissionCenter()
    let client = ClientController()
    let receiver = ReceiverController()
    let loginItem: LoginItem
    let updater: Updater
    @Published private(set) var shortcutError = ""
    /// Permissions stay tied to the old location until the app is opened again.
    @Published private(set) var appMoved = false
    @Published var menuBarOnly: Bool {
        didSet {
            defaults.set(menuBarOnly, forKey: "desklinkMenuBarOnly")
            applyPresentationMode()
        }
    }
    private let defaults: UserDefaults
    private var subscriptions = Set<AnyCancellable>()
    private var mainWindow: NSWindow?
    private let sessionShortcut = SessionShortcut()
    private let wakePanel = WakePanel()
    private let failureGuard = FailureGuard()
    private var launched = false

    init(defaults: UserDefaults = .standard, updater: Updater = UpdateInstaller.forThisApp()) {
        self.defaults = defaults
        self.updater = updater
        loginItem = LoginItem(defaults: defaults)
        menuBarOnly = defaults.bool(forKey: "desklinkMenuBarOnly")
        MacRole.adoptEarlierChoice(in: defaults)
        _ = DeskLinkLogger.shared
        sessionShortcut.onAction = { [weak self] in self?.toggleClientSession() }
        sessionShortcut.onRegistrationChanged = { [weak self] status in
            self?.shortcutError = status == 0 ? "" :
                "The shortcut ⌘⌥⇧X isn't available (error \(status)). Another app may be using it."
            if status != 0, let message = self?.shortcutError {
                DeskLinkLogger.shared.warning(message)
            }
        }
        client.objectWillChange.merge(with: receiver.objectWillChange, updater.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &subscriptions)
        client.$status.combineLatest(client.$inputPaused)
            .sink { [weak self] status, inputPaused in
                guard let self else { return }
                // Client state is main-queue owned. Use the published new values:
                // @Published emits before its stored properties have changed.
                if (status == .active || status == .sleeping) && !inputPaused {
                    self.mainWindow?.orderOut(nil)
                }
                // Capture starts/stops before these published transitions.
                self.refreshSessionShortcut()
            }
            .store(in: &subscriptions)
        // Waking takes several seconds with no video window yet: show the progress
        // even in menu-only mode.
        client.$isWakingMainMac.removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateWakeNotice() }
            .store(in: &subscriptions)
        connectUpdater()
        receiver.onRunChoice = { [weak self] run in self?.defaults.set(!run, forKey: Self.receiverStoppedKey) }
        receiver.$status
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshSessionShortcut() }
            .store(in: &subscriptions)
        NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshSessionShortcut()
                self?.updateFailureGuard()
            }
            .store(in: &subscriptions)
    }

    /// Connecting, or with the main Mac asleep: what an update would change is not clear yet.
    var isSettling: Bool { client.isBusy && client.status != .active }

    private func connectUpdater() {
        updater.link = { [client, receiver] in
            if client.status == .active, let version = client.otherVersion {
                return Updater.Link(version: version, isMainMac: true, send: client.send)
            }
            if receiver.status == .active, let version = receiver.otherVersion {
                return Updater.Link(version: version, isMainMac: false, send: receiver.send)
            }
            return nil
        }
        updater.resumesSession = { [client] in client.isActive }
        updater.quit = {
            // macOS doesn't quit an app which is asking something.
            for window in NSApp.windows { window.attachedSheet.map(window.endSheet) }
            NSApp.terminate(nil)
        }
        client.onUpdateMessage = { [updater] in updater.received($0) }
        receiver.onUpdateMessage = { [updater] in updater.received($0) }
        client.$status.map { _ in }.merge(with: receiver.$status.map { _ in })
            .receive(on: DispatchQueue.main)
            .sink { [updater] in updater.linkChanged() }
            .store(in: &subscriptions)
    }

    /// Nil until the user chooses, on a new installation.
    private var role: MacRole? { MacRole.stored(in: defaults) }

    /// Only on the main Mac: a companion which fails returns its own keyboard to the user.
    private func updateFailureGuard() {
        guard launched else { return }
        if role == .main { failureGuard.start() } else { failureGuard.stop() }
    }

    /// The user says what this Mac does, for the first time or in Settings.
    func choose(_ role: MacRole) {
        guard launched, role != self.role, !client.isBusy, !receiver.isActive else { return }
        DeskLinkLogger.shared.info("This Mac is now used as: \(role.rawValue).")
        defaults.set(role.rawValue, forKey: MacRole.key)
        if role == .companion, receiver.status != .stopped {
            receiver.stop()
            // Turned off by the change, not by the user: on again if this Mac returns to it.
            defaults.removeObject(forKey: Self.receiverStoppedKey)
        }
        refreshSessionShortcut()
        updateFailureGuard()
        guard role == .main else { return }
        loginItem.enableOnce()
        permissions.refresh()
        // Without them the window, already open, asks for the permissions first.
        guard permissions.accessibilityGranted, permissions.screenRecordingGranted,
              !defaults.bool(forKey: Self.receiverStoppedKey) else { return }
        receiver.start()
    }

    func launch() {
        launched = true
        updateFailureGuard()
        permissions.refresh()
        client.startDiscovery()
        applyPresentationMode()
        refreshSessionShortcut()
        AppRelocation.current.onChange = { [weak self] in self?.handleRelocation() }
        AppRelocation.current.observe()
        updater.start()
        // Open and answering: an update which brought this version is complete.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { UpdateHelper.confirmLaunch() }
        switch role {
        case .main:
            loginItem.enableOnce()
            startReceiverOnLaunch()
        case .companion:
            // Passed by Tools/install.sh for one launch only; never stored.
            // Give discovery a moment to find the saved route first.
            guard defaults.bool(forKey: "desklinkResumeOnLaunch") else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.connectSavedClient() }
        case nil:
            showMainWindow() // Nothing else can be done before the choice.
        }
    }

    private func handleRelocation() {
        DeskLinkLogger.shared.warning("DeskLink was renamed, moved or replaced while it was open. Until it is reopened, macOS may refuse to capture the screen.")
        appMoved = true
        // Opening controls would interrupt a dedicated session on the companion.
        if launched, !client.isActive { showMainWindow() }
    }

    private static let receiverStoppedKey = "desklinkReceiverStopped"

    /// The companion is the main Mac's keyboard: after a restart nobody should need
    /// another one to press Start. "Turn Off" stays in force until undone.
    private func startReceiverOnLaunch() {
        guard !defaults.bool(forKey: Self.receiverStoppedKey) else {
            DeskLinkLogger.shared.info("Still turned off, as the user left it.")
            return
        }
        guard permissions.accessibilityGranted, permissions.screenRecordingGranted else {
            DeskLinkLogger.shared.warning("Not turned on at launch: Accessibility or Screen Recording permission is missing.")
            showMainWindow()
            return
        }
        DeskLinkLogger.shared.info("Turning on automatically at launch.")
        receiver.start(automatically: true)
        if receiver.status == .error { showMainWindow() }
    }

    private func updateWakeNotice() {
        guard launched, client.isWakingMainMac, !client.isInputCaptured else {
            let wasShown = wakePanel.isVisible
            wakePanel.hide()
            // The notice was all there was on screen: give the reason in its place.
            if wasShown, launched, client.status == .error { showMainWindow() }
            return
        }
        // Controls in front already show the same progress.
        if NSApp.isActive, mainWindow?.isVisible == true { return }
        wakePanel.show { [weak self] in self?.client.disconnect() }
    }

    private var isClientRole: Bool { role == .companion }

    func refreshSessionShortcut() {
        sessionShortcut.setEnabled(launched && isClientRole && !receiver.isActive && !client.isInputCaptured)
    }

    /// Shared by the menu and idle shortcut. Wi-Fi may stand in for the saved cable
    /// (ClientPreferences.wifiWithoutCable); never chooses any other route or
    /// silently repairs missing/revoked pairing credentials.
    func connectSavedClient() {
        guard launched, isClientRole, !receiver.isActive, !client.isBusy else { return }
        permissions.refresh()
        guard permissions.accessibilityGranted, permissions.inputMonitoringGranted else {
            showMainWindow()
            return
        }
        client.connectUsingSavedPreferences()
        if client.status == .error { showMainWindow() }
    }

    func toggleClientSession() {
        guard launched, isClientRole, !receiver.isActive else { return }
        if client.isBusy {
            DeskLinkLogger.shared.info("Session shortcut: disconnect or cancel.")
            client.disconnect()
        } else {
            DeskLinkLogger.shared.info("Session shortcut: connect with the saved choices.")
            connectSavedClient()
        }
    }

    func showMainWindow() {
        // Opening controls during a dedicated session is an explicit request to
        // use the companion locally. Never expose controls over captured input.
        if client.isActive { client.pauseInput() }
        wakePanel.hide()
        if mainWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 560, height: 700),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "DeskLink"
            window.isReleasedWhenClosed = false
            window.contentMinSize = NSSize(width: 520, height: 480)
            window.contentView = NSHostingView(rootView: ContentView(model: self))
            window.center()
            window.setFrameAutosaveName("DeskLinkMainWindow")
            mainWindow = window
        }
        permissions.refresh()
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func applyPresentationMode() {
        NSApp.setActivationPolicy(menuBarOnly ? .accessory : .regular)
        if menuBarOnly {
            // Do not hide the application: that would also hide the video window.
            mainWindow?.orderOut(nil)
        } else {
            showMainWindow()
        }
    }

    func shutdown() {
        launched = false
        failureGuard.stop() // First: from here on, disappearing is what was asked for.
        wakePanel.hide()
        sessionShortcut.stop()
        updater.stop()
        DeskLinkLogger.shared.info("DeskLink quitting.")
        client.shutdown()
        receiver.shutdown()
    }
}

/// Control windows are opened on demand instead of restored by a WindowGroup.
/// This lifecycle never closes or hides the separate remote-video window.
final class DeskLinkAppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.launch()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        model.showMainWindow()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.shutdown()
    }
}
