import AppKit
import CoreGraphics
import Darwin

enum LocalSession {
    /// Never bring DeskLink forward over the lock screen, nor change its resolution.
    static var isScreenLocked: Bool { readLock() }

    static var readLock: () -> Bool = { // Replaced only by tests.
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}

/// Hides this Mac's cursor while its input belongs to the main Mac.
///
/// AppKit only counts hide/unhide calls. macOS can bring the cursor back (display
/// sleep, login window, another app in front) without changing that count, so the
/// request has to be repeated instead of being trusted once made.
final class LocalCursor {
    private(set) var isHidden = false
    private let hideCursor: () -> Void
    private let unhideCursor: () -> Void
    private let cursorIsVisible: () -> Bool

    init(hide: @escaping () -> Void = { LocalCursor.allowHidingInBackground(); NSCursor.hide() },
         unhide: @escaping () -> Void = { NSCursor.unhide() },
         isVisible: @escaping () -> Bool = LocalCursor.systemCursorIsVisible) {
        hideCursor = hide
        unhideCursor = unhide
        cursorIsVisible = isVisible
    }

    /// Safe to repeat: always leaves exactly one pending hide.
    func hide() {
        if isHidden { unhideCursor() }
        hideCursor()
        isHidden = true
    }

    func show() {
        guard isHidden else { return }
        unhideCursor()
        isHidden = false
    }

    /// The cursor is on screen although this app asked for it to be hidden.
    var reappeared: Bool { isHidden && cursorIsVisible() }

    // Neither symbol is public API: a missing one only loses this extra protection.
    private static let isVisibleFunction: (@convention(c) () -> Int32)? = {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGCursorIsVisible").map {
            unsafeBitCast($0, to: (@convention(c) () -> Int32).self)
        }
    }()

    static func systemCursorIsVisible() -> Bool { isVisibleFunction.map { $0() != 0 } ?? false }

    /// Without this, the window server ignores a hide from an app that is not in front.
    @discardableResult
    static func allowHidingInBackground() -> Bool { backgroundHidingAllowed }

    private static let backgroundHidingAllowed: Bool = {
        typealias Connection = @convention(c) () -> Int32
        typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
        let global = UnsafeMutableRawPointer(bitPattern: -2)
        guard let connection = dlsym(global, "CGSMainConnectionID"),
              let setProperty = dlsym(global, "CGSSetConnectionProperty") else { return false }
        let id = unsafeBitCast(connection, to: Connection.self)()
        return unsafeBitCast(setProperty, to: SetProperty.self)(
            id, id, "SetsCursorInBackground" as CFString, kCFBooleanTrue) == 0
    }()
}

/// While the mouse is dissociated from the cursor, every captured event carries the
/// same location. A location that keeps changing proves that macOS undid it.
struct PointerDriftDetector {
    private var last: CGPoint?
    private var moves = 0

    /// One isolated jump is only a repositioning, such as a display change.
    mutating func isDrifting(at location: CGPoint) -> Bool {
        defer { last = location }
        guard let last, abs(location.x - last.x) > 0.01 || abs(location.y - last.y) > 0.01 else {
            moves = 0
            return false
        }
        moves += 1
        guard moves >= 3 else { return false }
        moves = 0
        return true
    }
}

/// Quick first retries, then at most one every 30 s if macOS keeps refusing.
struct PointerRecoveryThrottle {
    private var last = -TimeInterval.infinity
    private var interval: TimeInterval = 1

    mutating func allows(now: TimeInterval) -> Bool {
        guard now - last >= interval else { return false }
        interval = now - last > 60 ? 1 : min(interval * 2, 30)
        last = now
        return true
    }
}
