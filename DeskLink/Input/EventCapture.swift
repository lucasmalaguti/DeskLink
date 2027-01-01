import AppKit
import CoreGraphics
import Foundation

enum EventCaptureError: LocalizedError {
    case permissionMissing
    case tapCreationFailed
    case relativePointerModeFailed(CGError)

    var errorDescription: String? {
        switch self {
        case .permissionMissing:
            return "Allow Accessibility and Input Monitoring before connecting."
        case .tapCreationFailed:
            return "macOS refused to share the keyboard and trackpad. Check the permissions and reopen DeskLink."
        case .relativePointerModeFailed(let error):
            return "The pointer couldn't be handed over (error \(error.rawValue)). Quit and reopen DeskLink."
        }
    }
}

private struct DragDiagnosticSession {
    let pointerMode: String
    let startLocation: CGPoint
    let startTimestamp: CGEventTimestamp
    let button: Int64
    let eventNumber: Int64
    let clickState: Int64
    let startPressure: Double
    let subtype: Int64

    private(set) var lastLocation: CGPoint
    private(set) var rawDragCount = 0
    private var otherCount = 0
    private(set) var sumDeltaX: Int64 = 0
    private(set) var sumDeltaY: Int64 = 0
    private(set) var lastDragDeltaX: Int64 = 0
    private(set) var lastDragDeltaY: Int64 = 0
    private(set) var mismatchCount = 0
    private(set) var stationaryLocationCount = 0
    private(set) var maxMismatch = 0.0
    private(set) var samples: [String] = []

    init(event: CGEvent, relativePointerModeEnabled: Bool) {
        pointerMode = relativePointerModeEnabled ? "relative" : "absolute"
        startLocation = event.location
        lastLocation = event.location
        startTimestamp = event.timestamp
        button = event.getIntegerValueField(.mouseEventButtonNumber)
        eventNumber = event.getIntegerValueField(.mouseEventNumber)
        clickState = event.getIntegerValueField(.mouseEventClickState)
        startPressure = event.getDoubleValueField(.mouseEventPressure)
        subtype = event.getIntegerValueField(.mouseEventSubtype)
    }

    mutating func record(_ event: CGEvent) {
        rawDragCount += 1
        let deltaX = event.getIntegerValueField(.mouseEventDeltaX)
        let deltaY = event.getIntegerValueField(.mouseEventDeltaY)
        let location = event.location
        let stepX = Double(location.x - lastLocation.x)
        let stepY = Double(location.y - lastLocation.y)
        let mismatchX = abs(stepX - Double(deltaX))
        let mismatchY = abs(stepY - Double(deltaY))
        let mismatch = max(mismatchX, mismatchY)

        sumDeltaX = Self.clampedSum(sumDeltaX, deltaX)
        sumDeltaY = Self.clampedSum(sumDeltaY, deltaY)
        lastDragDeltaX = deltaX
        lastDragDeltaY = deltaY
        if mismatch > 0.5 {
            mismatchCount += 1
        }
        if abs(stepX) < 0.01,
           abs(stepY) < 0.01,
           deltaX != 0 || deltaY != 0 {
            stationaryLocationCount += 1
        }
        maxMismatch = max(maxMismatch, mismatch)

        if samples.count < 8 || Self.isPowerOfTwo(rawDragCount) {
            samples.append(
                "#\(rawDragCount) loc=\(Self.point(location)) step=\(Self.pair(stepX, stepY)) delta=(\(deltaX),\(deltaY))"
            )
            if samples.count > 14 {
                samples.remove(at: 8)
            }
        }
        lastLocation = location
    }

    /// Touches and anything else between the movements; counted, never described.
    mutating func recordOther() { otherCount += 1 }

    func summary(endingWith event: CGEvent) -> String {
        let endLocation = event.location
        let durationMilliseconds: Double
        if event.timestamp >= startTimestamp {
            durationMilliseconds =
                Double(event.timestamp - startTimestamp) / 1_000_000
        } else {
            durationMilliseconds = 0
        }
        let netLocation = CGPoint(
            x: endLocation.x - startLocation.x,
            y: endLocation.y - startLocation.y
        )
        let endDeltaX = event.getIntegerValueField(.mouseEventDeltaX)
        let endDeltaY = event.getIntegerValueField(.mouseEventDeltaY)

        return [
            "pointerMode=\(pointerMode)",
            "raw=\(rawDragCount)",
            "others=\(otherCount)",
            "durationMs=\(String(format: "%.1f", durationMilliseconds))",
            "button=\(button)",
            "eventNumber=\(eventNumber)→\(event.getIntegerValueField(.mouseEventNumber))",
            "clickState=\(clickState)→\(event.getIntegerValueField(.mouseEventClickState))",
            "pressure=\(String(format: "%.3f", startPressure))→\(String(format: "%.3f", event.getDoubleValueField(.mouseEventPressure)))",
            "subtype=\(subtype)",
            "start=\(Self.point(startLocation))",
            "end=\(Self.point(endLocation))",
            "locationNet=\(Self.point(netLocation))",
            "deltaSum=(\(sumDeltaX),\(sumDeltaY))",
            "lastDragDelta=(\(lastDragDeltaX),\(lastDragDeltaY))",
            "mouseUpDelta=(\(endDeltaX),\(endDeltaY))",
            "mismatch=\(mismatchCount)",
            "stationaryWithDelta=\(stationaryLocationCount)",
            "maxMismatch=\(String(format: "%.2f", maxMismatch))",
            "samples=[\(samples.joined(separator: "; "))]"
        ].joined(separator: " ")
    }

    private static func point(_ point: CGPoint) -> String {
        pair(Double(point.x), Double(point.y))
    }

    private static func pair(_ x: Double, _ y: Double) -> String {
        "(\(String(format: "%.2f", x)),\(String(format: "%.2f", y)))"
    }

    private static func clampedSum(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        guard overflow else { return sum }
        return rhs >= 0 ? .max : .min
    }

    private static func isPowerOfTwo(_ value: Int) -> Bool {
        value > 0 && (value & (value - 1)) == 0
    }
}

final class EventCapture {
    private var eventTap: CFMachPort?
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var tapStopped: DispatchSemaphore?
    private var onEvent: ((WireKind, Data) -> Void)?
    private var onEscapeChord: (() -> Void)?
    private var onPauseChord: (() -> Void)?
    private var escapeTriggered = false
    private var dragDiagnosticSession: DragDiagnosticSession?
    private var scrollDiagnostics = ScrollDiagnostics()
    private var relativePointerModeEnabled = false
    private var localCursorRestorePosition: CGPoint?
    private var drift = PointerDriftDetector() // Event tap thread only.
    /// The local pointer is moving although it should be anchored. Event tap thread.
    var onPointerDrift: (() -> Void)?

    var isRunning: Bool { eventTap != nil }

    /// From the hardware: the captured events never reach the session of this Mac.
    var isButtonDown: Bool {
        [.left, .right, .center].contains { CGEventSource.buttonState(.hidSystemState, button: $0) }
    }

    func start(
        onEvent: @escaping (WireKind, Data) -> Void,
        onEscapeChord: @escaping () -> Void,
        onPauseChord: @escaping () -> Void = {}
    ) throws {
        guard eventTap == nil else { return }
        guard AXIsProcessTrusted(), CGPreflightListenEventAccess() else {
            throw EventCaptureError.permissionMissing
        }

        self.onEvent = onEvent
        self.onEscapeChord = onEscapeChord
        self.onPauseChord = onPauseChord
        escapeTriggered = false
        scrollDiagnostics = ScrollDiagnostics()

        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let capture = Unmanaged<EventCapture>.fromOpaque(userInfo).takeUnretainedValue()
            return capture.handle(type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: Self.capturedEventMask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            self.onEvent = nil
            self.onEscapeChord = nil
            throw EventCaptureError.tapCreationFailed
        }

        eventTap = tap
        do {
            try enableRelativePointerMode()
        } catch {
            eventTap = nil
            CFMachPortInvalidate(tap)
            self.onEvent = nil
            self.onEscapeChord = nil
            throw error
        }

        let ready = DispatchSemaphore(value: 0)
        let stopped = DispatchSemaphore(value: 0)
        tapStopped = stopped
        let thread = Thread { [weak self, tap] in
            defer { stopped.signal() }
            guard let self else { return }
            let runLoop = CFRunLoopGetCurrent()
            self.tapRunLoop = runLoop
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(runLoop, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            ready.signal()
            CFRunLoopRun()
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        thread.name = "DeskLink Event Capture"
        thread.qualityOfService = .userInteractive
        tapThread = thread
        thread.start()
        ready.wait()
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let runLoop = tapRunLoop {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
                CFRunLoopStop(runLoop)
            }
            CFRunLoopWakeUp(runLoop)
        }
        tapStopped?.wait()
        tapStopped = nil
        if let summary = scrollDiagnostics.flush() {
            DeskLinkLogger.shared.info("Scroll capture/full \(summary)")
        }
        disableRelativePointerMode()
        eventTap = nil
        tapThread = nil
        tapRunLoop = nil
        onEvent = nil
        onEscapeChord = nil
        onPauseChord = nil
        escapeTriggered = false
        dragDiagnosticSession = nil
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        if escapeTriggered { return nil }
        if type == .keyDown,
           event.getIntegerValueField(.keyboardEventKeycode) == 35,
           event.flags.contains(.maskCommand), event.flags.contains(.maskAlternate),
           event.flags.contains(.maskShift) {
            escapeTriggered = true
            onPauseChord?()
            return nil
        }

        if type == .keyDown,
           event.getIntegerValueField(.keyboardEventKeycode) == 7,
           event.flags.contains(.maskCommand),
           event.flags.contains(.maskAlternate),
           event.flags.contains(.maskShift) {
            if !escapeTriggered {
                escapeTriggered = true
                onEscapeChord?()
            }
            return nil
        }

        var dragDiagnosticPayload: Data?
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            dragDiagnosticSession = DragDiagnosticSession(
                event: event,
                relativePointerModeEnabled: relativePointerModeEnabled
            )
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if dragDiagnosticSession == nil {
                dragDiagnosticSession = DragDiagnosticSession(
                    event: event,
                    relativePointerModeEnabled: relativePointerModeEnabled
                )
            }
            dragDiagnosticSession?.record(event)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            if let session = dragDiagnosticSession {
                dragDiagnosticPayload = Data(
                    session.summary(endingWith: event).utf8
                )
            }
            dragDiagnosticSession = nil
        default:
            dragDiagnosticSession?.recordOther()
        }

        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if relativePointerModeEnabled, drift.isDrifting(at: event.location) { onPointerDrift?() }
        default: break
        }

        if Self.usesCompactPointerMessage(for: type) {
            let pointer = PointerMoveMessage(
                eventType: type.rawValue,
                deltaX: Int32(clamping: event.getIntegerValueField(.mouseEventDeltaX)),
                deltaY: Int32(clamping: event.getIntegerValueField(.mouseEventDeltaY)),
                flags: event.flags.rawValue,
                button: UInt32(clamping: event.getIntegerValueField(.mouseEventButtonNumber))
            )
            onEvent?(.pointerMove, pointer.encoded)
        } else if type == .scrollWheel {
            if let frame = RemoteScrollEvent.frame(for: event) {
                onEvent?(frame.kind, frame.payload)
                if let summary = scrollDiagnostics.record(event) {
                    DeskLinkLogger.shared.info("Scroll capture/full \(summary)")
                }
            }
        } else if let flattened = event.data {
            // Drag events retain their complete CGEvent representation. This matters
            // for macOS three-finger dragging, whose synthesized mouse sequence
            // carries more state than only a button number and movement delta.
            onEvent?(.inputEvent, flattened as Data)
        }
        if let dragDiagnosticPayload {
            onEvent?(.dragDiagnostic, dragDiagnosticPayload)
        }

        // Returning nil makes the companion input dedicated to the remote Mac.
        return nil
    }

    private func enableRelativePointerMode() throws {
        guard !relativePointerModeEnabled else { return }

        localCursorRestorePosition = CGEvent(source: nil)?.location
        let mainDisplayBounds = CGDisplayBounds(CGMainDisplayID())
        let center = CGPoint(
            x: mainDisplayBounds.midX,
            y: mainDisplayBounds.midY
        )
        _ = CGWarpMouseCursorPosition(center)

        let result = CGAssociateMouseAndMouseCursorPosition(0)
        guard result == .success else {
            if let localCursorRestorePosition {
                _ = CGWarpMouseCursorPosition(localCursorRestorePosition)
            }
            self.localCursorRestorePosition = nil
            throw EventCaptureError.relativePointerModeFailed(result)
        }
        relativePointerModeEnabled = true
    }

    /// macOS reconnects the mouse to the cursor by itself, for example when the
    /// display sleeps or another app comes to the front. Main thread.
    func reassertRelativePointerMode() {
        guard isRunning, relativePointerModeEnabled else { return }
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        _ = CGAssociateMouseAndMouseCursorPosition(1)
        // Warping briefly suspends mouse input; skip it when nothing has moved.
        if let location = CGEvent(source: nil)?.location,
           abs(location.x - center.x) > 1 || abs(location.y - center.y) > 1 {
            _ = CGWarpMouseCursorPosition(center)
        }
        let result = CGAssociateMouseAndMouseCursorPosition(0)
        if result != .success {
            DeskLinkLogger.shared.warning("macOS refused to lock the local pointer (error \(result.rawValue)).")
        }
    }

    private func disableRelativePointerMode() {
        guard relativePointerModeEnabled || localCursorRestorePosition != nil else {
            return
        }

        if relativePointerModeEnabled {
            _ = CGAssociateMouseAndMouseCursorPosition(1)
        }
        if let localCursorRestorePosition {
            _ = CGWarpMouseCursorPosition(localCursorRestorePosition)
        }
        relativePointerModeEnabled = false
        localCursorRestorePosition = nil
    }

    static func usesCompactPointerMessage(for type: CGEventType) -> Bool {
        type == .mouseMoved
    }

    private static let capturedEventMask: CGEventMask = {
        let eventTypes: [UInt32] = [
            CGEventType.leftMouseDown.rawValue,
            CGEventType.leftMouseUp.rawValue,
            CGEventType.rightMouseDown.rawValue,
            CGEventType.rightMouseUp.rawValue,
            CGEventType.mouseMoved.rawValue,
            CGEventType.leftMouseDragged.rawValue,
            CGEventType.rightMouseDragged.rawValue,
            CGEventType.keyDown.rawValue,
            CGEventType.keyUp.rawValue,
            CGEventType.flagsChanged.rawValue,
            UInt32(NSEvent.EventType.systemDefined.rawValue),
            UInt32(NSEvent.EventType.rotate.rawValue),
            UInt32(NSEvent.EventType.beginGesture.rawValue),
            UInt32(NSEvent.EventType.endGesture.rawValue),
            CGEventType.scrollWheel.rawValue,
            CGEventType.tabletPointer.rawValue,
            CGEventType.tabletProximity.rawValue,
            CGEventType.otherMouseDown.rawValue,
            CGEventType.otherMouseUp.rawValue,
            CGEventType.otherMouseDragged.rawValue,
            UInt32(NSEvent.EventType.gesture.rawValue),
            UInt32(NSEvent.EventType.magnify.rawValue),
            UInt32(NSEvent.EventType.swipe.rawValue),
            UInt32(NSEvent.EventType.smartMagnify.rawValue),
            UInt32(NSEvent.EventType.quickLook.rawValue),
            UInt32(NSEvent.EventType.pressure.rawValue),
            UInt32(NSEvent.EventType.directTouch.rawValue)
        ]

        return eventTypes.reduce(CGEventMask(0)) { mask, rawType in
            guard rawType < 64 else { return mask }
            return mask | (CGEventMask(1) << rawType)
        }
    }()

}

enum LocalForeground {
    static func activate() { NSApp.activate(ignoringOtherApps: true) }
}
