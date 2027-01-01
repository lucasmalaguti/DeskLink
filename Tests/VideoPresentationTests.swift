import AppKit
import CoreMedia
import Foundation

/// Window checks are performed while local access is paused: never take over the
/// desktop, capture input, request sleep or change the physical display power.
@main
struct VideoPresentationTests {
    static func check(_ condition: @autoclosure () -> Bool, _ label: String) {
        guard condition() else { fatalError("FAIL: \(label)") }
        print("PASS: \(label)")
    }

    /// The only real cursor test: hides it for about 0.1 s without coming to the
    /// front. macOS silently ignored such a request in 0.6.5 and earlier.
    static func checkBackgroundHiding() {
        let settle = { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        guard !NSApp.isActive, LocalCursor.systemCursorIsVisible() else {
            print("SKIP: another app is hiding the cursor right now; background hiding not measured")
            return
        }
        let cursor = LocalCursor()
        cursor.hide(); cursor.hide(); settle()
        let hidden = !LocalCursor.systemCursorIsVisible()
        cursor.show(); settle()
        check(hidden, "macOS hides the cursor although DeskLink is not the app in front")
        check(LocalCursor.systemCursorIsVisible(), "the cursor returns when the session ends")
    }

    static func main() {
        _ = NSApplication.shared
        checkBackgroundHiding()
        let options = DedicatedVideoPresentation.options
        check(options.contains(.hideMenuBar), "dedication fully hides the local menu bar")
        check(options.contains(.hideDock), "dedication fully hides the local Dock")
        check(!options.contains(.autoHideMenuBar) && !options.contains(.autoHideDock),
              "local menu/Dock cannot reappear at a screen edge")
        check(!options.contains(.disableForceQuit) && !options.contains(.disableSessionTermination)
              && !options.contains(.disableProcessSwitching), "presentation does not disable system escape/security controls")
        let bounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let notch = NSEdgeInsets(top: 37, left: 0, bottom: 0, right: 0)
        check(DedicatedVideoPresentation.videoFrame(in: bounds, safeAreaInsets: notch)
              == bounds, "MacBook Pro image occupies the whole panel, including the menu strip")
        check(DedicatedVideoPresentation.videoFrame(in: bounds, safeAreaInsets: NSEdgeInsets()) == bounds,
              "MacBook Air without notch retains full-panel viewport")
        check(DedicatedVideoPresentation.videoFrame(in: bounds,
              safeAreaInsets: NSEdgeInsets(top: 0, left: 5, bottom: 8, right: 7))
              == bounds, "No safe-area inset can shrink the remote monitor")
        let extreme = DedicatedVideoPresentation.videoFrame(in: bounds,
              safeAreaInsets: NSEdgeInsets(top: 2000, left: 2000, bottom: 2000, right: 2000))
        check(extreme.width >= 0 && extreme.height >= 0, "Display transitions cannot produce negative viewport sizes")
        let originalOptions = NSApp.presentationOptions
        let controller = VideoDisplayController()
        controller.setLocalAccess(true)
        controller.present()
        // Never order the window just to discover it in NSApp.windows. A window
        // that has never been visible need not appear in AppKit's ordered list.
        let windowValue = Mirror(reflecting: controller).children.first { $0.label == "window" }?.value
        guard let windowValue,
              let window = Mirror(reflecting: windowValue).children.first?.value as? NSWindow
        else { fatalError("Dedicated video window was not created") }

        check(window.canBecomeKey, "borderless panel can receive keyboard focus")
        check(window.canBecomeMain, "dedicated panel can become the app main window")
        check(window.level == DedicatedVideoPresentation.windowLevel
              && window.level.rawValue > NSWindow.Level.statusBar.rawValue,
              "remote video covers the local menu/status windows")
        check(window.level.rawValue < NSWindow.Level.screenSaver.rawValue,
              "video remains below system security UI")
        check(!window.hidesOnDeactivate, "dedicated panel survives app deactivation")
        check(!window.isVisible, "creating the panel respects paused local access")
        if let screen = DisplayRequest.preferredClientScreen() {
            check(window.constrainFrameRect(screen.frame, to: screen) == screen.frame,
                  "AppKit cannot push the dedicated frame below the local menu bar")
            window.contentView?.layoutSubtreeIfNeeded()
            check(window.contentView?.layer?.sublayers?.first?.frame == window.contentView?.bounds,
                  "Actual video layer fills the entire content view")
        }

        controller.setSleeping(true)
        let labels = { window.contentView?.subviews.compactMap { $0 as? NSTextField } ?? [] }
        controller.setNotice("Waking")
        check(labels().contains { $0.stringValue == "Waking" && !$0.isHidden }, "waking progress is readable over the black panel")
        let short = labels().first { !$0.isHidden }?.frame ?? .zero
        controller.setNotice("No image from the main Mac\n\n" + String(repeating: "A reason long enough to need several lines. ", count: 6))
        window.contentView?.layoutSubtreeIfNeeded()
        let long = labels().first { !$0.isHidden }?.frame ?? .zero
        check(long.height > short.height && abs(long.midY - (window.contentView?.bounds.midY ?? 0)) < 1
              && window.contentView?.bounds.contains(long) == true, "a long explanation fits, centered on the panel")
        controller.setNotice(nil)
        check(labels().allSatisfy(\.isHidden), "notice disappears with the remote image")
        controller.setSleeping(false)
        controller.reassertPresentation()
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        check(!window.isVisible, "sleep/wake/activation retries cannot override local access")
        check(NSApp.presentationOptions == originalOptions, "paused session preserves local presentation options")

        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        controller.setLocalAccess(false)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        check(!window.isVisible, "dedication cannot present over an inactive user session")
        controller.setLocalAccess(true)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        check(!window.isVisible, "returning to the user session still respects local access")

        controller.stop()
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        check(!window.isVisible, "stopped session stays hidden after notifications")
        check(NSApp.presentationOptions == originalOptions, "stop restores original presentation options")

        let decoder = VideoDisplayController()
        let lock = NSLock()
        var requests = 0
        decoder.onNeedsKeyFrame = { lock.lock(); requests += 1; lock.unlock() }
        func receive(_ count: Int) -> Int {
            for index in 0..<count { decoder.display(VideoFrameMessage(sequenceNumber: UInt64(index), isKeyFrame: false, encodedSample: Data([1]))) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            lock.lock(); defer { lock.unlock() }
            return requests
        }
        check(receive(20) == 1, "an image which cannot be continued asks once for a complete frame, not once per frame")
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        check(receive(1) == 2, "the request is repeated while no complete frame arrives")

        func image(_ codec: String, _ width: Int, _ height: Int, _ mark: UInt8) -> VideoStreamConfiguration {
            VideoStreamConfiguration(codec: codec, pixelWidth: width, pixelHeight: height, parameterSets: [Data([mark]), Data([1]), Data([1])])
        }
        func format(_ value: VideoStreamConfiguration) -> CMVideoFormatDescription? {
            VideoDisplayController.makeFormatDescription(codec: value.codec, parameterSets: value.parameterSets)
        }
        let fake = FakePanel(), sharp = VideoDisplayController(panel: ClientPanel(hardware: fake))
        sharp.configure(image("hevc-hvcc", 3024, 1964, 1))
        check(fake.applied.isEmpty, "without a dedicated window the resolution is untouched")
        sharp.presentResourceTestWindow()
        sharp.configure(image("h264-avcc", 2048, 1330, 2))
        check(fake.applied.isEmpty, "an ordinary image keeps the user's resolution")
        sharp.configure(image("hevc-hvcc", 3024, 1964, 3))
        check(fake.current == FakePanel.native1x, "a sharp image on the panel uses all of its pixels")
        sharp.screenLocked()
        check(fake.current == FakePanel.user, "the lock screen is shown in the user's resolution")
        LocalSession.readLock = { true }
        sharp.configure(image("hevc-hvcc", 3024, 1964, 8))
        check(fake.current == FakePanel.user, "an image arriving behind the lock screen does not change it again")
        LocalSession.readLock = { false }
        sharp.configure(image("hevc-hvcc", 3024, 1964, 4))
        check(fake.current == FakePanel.native1x, "the sharp image returns after unlocking")
        sharp.setLocalAccess(true)
        check(fake.current == FakePanel.user, "local access returns the user's resolution")
        fake.applied = []
        sharp.configure(image("hevc-hvcc", 3024, 1964, 5))
        check(fake.applied.isEmpty, "images received during local access do not take it away again")
        sharp.stop()
        let ending = FakePanel(), last = VideoDisplayController(panel: ClientPanel(hardware: ending))
        last.presentResourceTestWindow()
        last.configure(image("hevc-hvcc", 3024, 1964, 6))
        last.stop()
        check(ending.applied == [1, 5], "ending the session returns the user's resolution")
        check(format(image("av1", 3024, 1964, 7)) == nil
              && format(image("hevc-hvcc", 3024, 1964, 7)) == nil, "unknown or damaged streams are refused, not guessed")
        print("PASS: video presentation checks (no display/input takeover)")
    }
}
