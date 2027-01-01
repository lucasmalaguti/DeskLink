import AppKit

/// Opt-in: briefly shows the real dedicated window (no capture/network/input).
/// Always restores the desktop; tests both normal and menu-only activation.
@main
enum VideoFullPanelIntegration {
    static var controller: VideoDisplayController?
    static var failures = 0
    static var checks = 0
    static var previousApp: NSRunningApplication?
    static var originalOptions: NSApplication.PresentationOptions = []
    static var originalMenuVisible = true

    static func check(_ result: Bool, _ label: String) {
        checks += 1
        if !result { failures += 1 }
        print("\(result ? "PASS" : "FAIL"): \(label)")
    }

    static func main() {
        _ = NSApplication.shared
        previousApp = NSWorkspace.shared.frontmostApplication
        originalOptions = NSApp.presentationOptions
        originalMenuVisible = NSMenu.menuBarVisible()
        DispatchQueue.main.async { run(policy: .accessory) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { finish(timeout: true) }
        NSApp.run()
    }

    static func run(policy: NSApplication.ActivationPolicy) {
        NSApp.setActivationPolicy(policy)
        NSApp.activate(ignoringOtherApps: true)
        let controller = VideoDisplayController()
        Self.controller = controller
        controller.present()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            let optional = Mirror(reflecting: controller).children.first { $0.label == "window" }!.value
            let window = Mirror(reflecting: optional).children.first!.value as! NSWindow
            let screen = DisplayRequest.preferredClientScreen()!
            let label = policy == .accessory ? "menu-only" : "normal"
            check(window.isVisible && window.frame == screen.frame, "\(label): live window covers full screen.frame")
            check(window.contentView?.layer?.sublayers?.first?.frame == window.contentView?.bounds,
                  "\(label): live video covers the full window, no reserved menu strip")
            check(window.level.rawValue > NSWindow.Level.statusBar.rawValue
                  && window.level.rawValue < NSWindow.Level.popUpMenu.rawValue,
                  "\(label): covers local status bar but stays below system pop-up UI")
            check(!NSMenu.menuBarVisible(), "\(label): AppKit reports local menu hidden")
            controller.setLocalAccess(true)
            check(!window.isVisible, "\(label): pause hides the entire dedicated window")
            check(NSApp.presentationOptions == originalOptions && NSMenu.menuBarVisible() == originalMenuVisible,
                  "\(label): pause restores menu/presentation state")
            controller.stop()
            Self.controller = nil
            if policy == .accessory { run(policy: .regular) }
            else { finish(timeout: false) }
        }
    }

    static func finish(timeout: Bool) {
        controller?.stop()
        previousApp?.activate(options: [])
        if timeout { print("FAIL: presentation test timed out") }
        print("\(checks) live full-panel checks; failures=\(failures)")
        exit(timeout || failures > 0 ? 1 : 0)
    }
}
