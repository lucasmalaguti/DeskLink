import AppKit
import Carbon

@main
enum SessionShortcutTests {
    static func main() {
        _ = NSApplication.shared
        Timer.scheduledTimer(withTimeInterval: 0.01, repeats: false) { _ in runChecks(); exit(0) }
        NSApp.run()
    }

    private static func runChecks() {
        var keyDown = true
        var actions = 0
        var registrationError: OSStatus = 0
        let shortcut = SessionShortcut(isXDown: { keyDown })
        shortcut.onAction = { actions += 1 }
        shortcut.onRegistrationChanged = { registrationError = $0 }
        shortcut.setEnabled(true)
        check(!shortcut.isRegistered, "held escape X does not register/start again")
        keyDown = false
        pump()
        check(shortcut.isRegistered && registrationError == noErr,
              "Carbon registers the released chord (status=\(registrationError))")
        shortcut.handleHotKey(kind: UInt32(kEventHotKeyReleased))
        pump()
        check(actions == 0, "orphan release is ignored")
        for _ in 0..<5 { shortcut.handleHotKey(kind: UInt32(kEventHotKeyPressed)) }
        pump()
        check(actions == 0, "key-down and repeats do not start a session")
        shortcut.handleHotKey(kind: UInt32(kEventHotKeyReleased))
        pump()
        check(actions == 1, "release invokes exactly one action")
        shortcut.handleHotKey(kind: UInt32(kEventHotKeyReleased))
        pump()
        check(actions == 1, "duplicate release cannot toggle twice")

        shortcut.handleHotKey(kind: UInt32(kEventHotKeyPressed))
        shortcut.handleHotKey(kind: UInt32(kEventHotKeyReleased))
        shortcut.setEnabled(false)
        shortcut.setEnabled(true)
        pump()
        check(actions == 1, "disable/reenable invalidates a queued action")
        shortcut.setEnabled(false)
        shortcut.handleHotKey(kind: UInt32(kEventHotKeyPressed))
        shortcut.handleHotKey(kind: UInt32(kEventHotKeyReleased))
        pump()
        check(!shortcut.isRegistered && actions == 1, "dedicated input disables global shortcut")
        keyDown = true
        shortcut.setEnabled(true)
        shortcut.setEnabled(false)
        keyDown = false
        pump()
        check(!shortcut.isRegistered, "cancelling pending release cannot register later")

        // Verify Carbon's installed callback and hotkey-ID filtering using
        // app-local Carbon messages, not CGEvent/HID input sent to the Mac.
        shortcut.setEnabled(true)
        send(kind: kEventHotKeyPressed, signature: 0x42414421)
        send(kind: kEventHotKeyReleased, signature: 0x444C5348)
        pump()
        check(actions == 1, "foreign Carbon hotkey IDs are ignored")
        send(kind: kEventHotKeyPressed, signature: 0x444C5348)
        send(kind: kEventHotKeyReleased, signature: 0x444C5348)
        pump()
        check(actions == 2, "installed Carbon handler routes its matching shortcut")
        keyDown = true
        send(kind: kEventHotKeyPressed, signature: 0x444C5348)
        send(kind: kEventHotKeyReleased, signature: 0x444C5348)
        pump()
        check(actions == 2, "releasing modifiers before X cannot start capture early")
        keyDown = false
        pump()
        check(actions == 3, "action follows the physical X release")
        keyDown = true
        send(kind: kEventHotKeyPressed, signature: 0x444C5348)
        send(kind: kEventHotKeyReleased, signature: 0x444C5348)
        pump()
        shortcut.setEnabled(false)
        keyDown = false
        pump()
        check(actions == 3, "disabling cancels an action waiting for physical release")
        shortcut.setEnabled(true)
        let conflicting = SessionShortcut(isXDown: { false })
        var conflictError: OSStatus = 0
        conflicting.onRegistrationChanged = { conflictError = $0 }
        conflicting.setEnabled(true)
        check(!conflicting.isRegistered && conflictError != noErr, "shortcut conflict reports an error")
        conflicting.stop()
        shortcut.stop()
        check(!shortcut.isRegistered, "stop unregisters shortcut")
        conflicting.setEnabled(true)
        check(conflicting.isRegistered, "released registration can be reused")
        conflicting.stop()
        print("PASS: 17 session-shortcut checks")
    }

    private static func send(kind: Int, signature: OSType) {
        var event: EventRef?
        guard CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kind), 0, 0, &event) == noErr,
              let event else { fatalError("Cannot create app-local test event") }
        defer { ReleaseEvent(event) }
        var identifier = EventHotKeyID(signature: signature, id: 1)
        SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                          MemoryLayout<EventHotKeyID>.size, &identifier)
        SendEventToEventTarget(event, GetApplicationEventTarget())
    }

    private static func pump() { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1)) }
    private static func check(_ condition: Bool, _ message: String) {
        guard condition else { fputs("FAIL: \(message)\n", stderr); exit(1) }
        print("PASS: \(message)")
    }
}
