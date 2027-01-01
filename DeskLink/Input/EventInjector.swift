import AppKit
import CoreGraphics
import Foundation

struct DragPointerState {
    private(set) var location: CGPoint?

    mutating func begin(at currentLocation: CGPoint) -> CGPoint {
        location = currentLocation
        return currentLocation
    }

    mutating func move(
        deltaX: Int64,
        deltaY: Int64,
        currentLocation: CGPoint,
        screens: [CGRect] = []
    ) -> CGPoint {
        let base = location ?? currentLocation
        let constrained = PointerBounds.move(from: base,
            delta: CGPoint(x: CGFloat(deltaX), y: CGFloat(deltaY)), screens: screens)
        location = constrained
        return constrained
    }

    mutating func end(at currentLocation: CGPoint) -> CGPoint {
        let target = location ?? currentLocation
        location = nil
        return target
    }

    mutating func reset() {
        location = nil
    }
}

enum RemoteMouseEventSanitizer {
    private static let supportedTypes: Set<CGEventType> = [
        .leftMouseDown, .leftMouseUp, .leftMouseDragged,
        .rightMouseDown, .rightMouseUp, .rightMouseDragged,
        .otherMouseDown, .otherMouseUp, .otherMouseDragged
    ]

    private static let draggedTypes: Set<CGEventType> = [
        .leftMouseDragged, .rightMouseDragged, .otherMouseDragged
    ]

    static func rebuild(
        _ remoteEvent: CGEvent,
        source: CGEventSource?
    ) -> CGEvent? {
        guard supportedTypes.contains(remoteEvent.type),
              let button = CGMouseButton(rawValue: UInt32(clamping:
                  remoteEvent.getIntegerValueField(.mouseEventButtonNumber)
              )),
              let rebuilt = CGEvent(
                  mouseEventSource: source,
                  mouseType: remoteEvent.type,
                  mouseCursorPosition: remoteEvent.location,
                  mouseButton: button
              ) else {
            return nil
        }

        // A flattened event can retain companion-specific low-level pointer
        // metadata. Rebuild only the public mouse fields so the main Mac's
        // WindowServer owns the final position and window association.
        rebuilt.setIntegerValueField(
            .mouseEventSubtype,
            value: remoteEvent.getIntegerValueField(.mouseEventSubtype)
        )
        rebuilt.setIntegerValueField(
            .mouseEventNumber,
            value: remoteEvent.getIntegerValueField(.mouseEventNumber)
        )
        rebuilt.setIntegerValueField(
            .mouseEventClickState,
            value: remoteEvent.getIntegerValueField(.mouseEventClickState)
        )
        rebuilt.setIntegerValueField(
            .mouseEventButtonNumber,
            value: remoteEvent.getIntegerValueField(.mouseEventButtonNumber)
        )
        rebuilt.setIntegerValueField(
            .mouseEventInstantMouser,
            value: remoteEvent.getIntegerValueField(.mouseEventInstantMouser)
        )
        rebuilt.setDoubleValueField(
            .mouseEventPressure,
            value: remoteEvent.getDoubleValueField(.mouseEventPressure)
        )

        if draggedTypes.contains(remoteEvent.type) {
            rebuilt.setIntegerValueField(
                .mouseEventDeltaX,
                value: remoteEvent.getIntegerValueField(.mouseEventDeltaX)
            )
            rebuilt.setIntegerValueField(
                .mouseEventDeltaY,
                value: remoteEvent.getIntegerValueField(.mouseEventDeltaY)
            )
        } else {
            // A button transition happens at an absolute target. Relative
            // residue on mouse-down/up must not move the cursor a second time.
            rebuilt.setIntegerValueField(.mouseEventDeltaX, value: 0)
            rebuilt.setIntegerValueField(.mouseEventDeltaY, value: 0)
        }

        rebuilt.flags = remoteEvent.flags
        rebuilt.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
        return rebuilt
    }
}

final class EventInjector {
    private let source = CGEventSource(stateID: .hidSystemState)
    private var pressedKeys = Set<CGKeyCode>()
    private var pressedButtons = Set<CGMouseButton>()
    private var dragPointerState = DragPointerState()
    private var lastRemotePointer: TimeInterval = 0
    private var scrollDiagnostics = ScrollDiagnostics()
    private let postEvent: (CGEvent, CGEventTapLocation) -> Void

    init(postEvent: @escaping (CGEvent, CGEventTapLocation) -> Void = { event, tap in
        event.post(tap: tap)
    }) {
        self.postEvent = postEvent
        source?.localEventsSuppressionInterval = 0
    }

    func recoverCursor(force: Bool = false) {
        // Reassert visibility once when remote pointing resumes after idle/local use.
        // Do not reset the cursor shape or warp the pointer while dragging.
        let now = ProcessInfo.processInfo.systemUptime
        let idle = now - lastRemotePointer
        lastRemotePointer = now
        guard force || (idle > 0.75 && pressedButtons.isEmpty) else { return }
        NSCursor.setHiddenUntilMouseMoves(false)
        CGDisplayShowCursor(CGMainDisplayID())
    }

    private func constrained(_ point: CGPoint) -> CGPoint {
        PointerBounds.constrain(point, to: PointerBounds.currentScreens())
    }

    func post(flattenedEvent data: Data) {
        postNow(flattenedEvent: data)
    }

    func post(pointerMove message: PointerMoveMessage) {
        guard let eventType = CGEventType(rawValue: message.eventType),
              eventType == .mouseMoved,
              let button = CGMouseButton(rawValue: message.button) else {
            return
        }

        recoverCursor()
        let current = constrained(CGEvent(source: nil)?.location ?? .zero)
        let target = PointerBounds.move(from: current,
            delta: CGPoint(x: CGFloat(message.deltaX), y: CGFloat(message.deltaY)),
            screens: PointerBounds.currentScreens())
        guard let event = CGEvent(
            mouseEventSource: source,
            mouseType: eventType,
            mouseCursorPosition: target,
            mouseButton: button
        ) else {
            return
        }

        event.flags = CGEventFlags(rawValue: message.flags)
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(target.x - current.x))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(target.y - current.y))
        event.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
        postEvent(event, .cghidEventTap)
    }

    func post(scroll message: ScrollMessage) {
        guard let event = CGEvent(
            scrollWheelEvent2Source: source,
            units: .pixel,
            wheelCount: 3,
            wheel1: message.pointDelta1,
            wheel2: message.pointDelta2,
            wheel3: message.pointDelta3
        ) else {
            return
        }

        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: Int64(message.lineDelta1))
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: Int64(message.lineDelta2))
        event.setIntegerValueField(.scrollWheelEventDeltaAxis3, value: Int64(message.lineDelta3))
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: Int64(message.pointDelta1))
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(message.pointDelta2))
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis3, value: Int64(message.pointDelta3))
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: message.fixedDelta1)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: message.fixedDelta2)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis3, value: message.fixedDelta3)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(message.phase))
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(message.momentumPhase))
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: Int64(message.isContinuous))
        event.flags = CGEventFlags(rawValue: message.flags)
        postScrollEvent(event, transport: "legacy")
    }

    func releaseAll(completion: (() -> Void)? = nil) {
        releaseAllNow()
        completion?()
    }

    private func postNow(flattenedEvent data: Data) {
        guard let event = CGEvent(withDataAllocator: nil, data: data as CFData) else {
            return
        }
        if event.type == .scrollWheel {
            postScrollEvent(event, transport: "full")
            return
        }

        let remoteLocation = event.location
        let remoteDeltaX = event.getIntegerValueField(.mouseEventDeltaX)
        let remoteDeltaY = event.getIntegerValueField(.mouseEventDeltaY)
        let wasDragging = dragPointerState.location != nil
        event.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
        adaptPointerLocation(for: event)
        let eventToPost = RemoteMouseEventSanitizer.rebuild(
            event,
            source: source
        ) ?? event
        trackState(for: eventToPost)
        postEvent(eventToPost, .cghidEventTap)

        if wasDragging,
           Self.mouseUpTypes.contains(event.type) {
            DeskLinkLogger.shared.info(
                "Drag release normalized — remote origin \(Self.point(remoteLocation)), remote delta (\(remoteDeltaX), \(remoteDeltaY)), destination \(Self.point(eventToPost.location)), injected delta (0, 0), event \(eventToPost.getIntegerValueField(.mouseEventNumber))."
            )
        }
    }

    private func postScrollEvent(_ event: CGEvent, transport: String) {
        let tap = RemoteScrollEvent.postingLocation(for: event)
        RemoteScrollEvent.retarget(event,
            location: constrained(dragPointerState.location ?? CGEvent(source: nil)?.location ?? .zero),
            timestamp: CGEventTimestamp(DispatchTime.now().uptimeNanoseconds))
        postEvent(event, tap)
        if let summary = scrollDiagnostics.record(event) {
            DeskLinkLogger.shared.info("Scroll injection/\(transport) tap=\(tap.rawValue) \(summary)")
        }
    }

    private func adaptPointerLocation(for event: CGEvent) {
        let pointerTypes: Set<CGEventType> = [
            .leftMouseDown, .leftMouseUp,
            .rightMouseDown, .rightMouseUp,
            .mouseMoved, .leftMouseDragged, .rightMouseDragged,
            .scrollWheel, .otherMouseDown, .otherMouseUp, .otherMouseDragged
        ]
        let gestureTypes: Set<UInt32> = [18, 19, 20, 29, 30, 31, 32, 33, 34, 37]
        guard pointerTypes.contains(event.type) || gestureTypes.contains(event.type.rawValue) else {
            return
        }

        let current = constrained(CGEvent(source: nil)?.location ?? event.location)
        if pointerTypes.contains(event.type), event.type != .scrollWheel { recoverCursor() }
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            event.location = dragPointerState.begin(at: current)

        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let previous = constrained(dragPointerState.location ?? current)
            let deltaX = event.getIntegerValueField(.mouseEventDeltaX)
            let deltaY = event.getIntegerValueField(.mouseEventDeltaY)
            event.location = dragPointerState.move(
                deltaX: deltaX,
                deltaY: deltaY,
                currentLocation: current,
                screens: PointerBounds.currentScreens()
            )
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64(event.location.x - previous.x))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64(event.location.y - previous.y))

        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            event.location = constrained(dragPointerState.end(at: current))

        case .mouseMoved:
            event.location = PointerBounds.move(from: current,
                delta: CGPoint(x: CGFloat(event.getIntegerValueField(.mouseEventDeltaX)),
                               y: CGFloat(event.getIntegerValueField(.mouseEventDeltaY))),
                screens: PointerBounds.currentScreens())
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64(event.location.x - current.x))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64(event.location.y - current.y))

        default:
            event.location = dragPointerState.location ?? current
        }
    }

    private func trackState(for event: CGEvent) {
        let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
        switch event.type {
        case .keyDown:
            pressedKeys.insert(keyCode)
        case .keyUp:
            pressedKeys.remove(keyCode)
        case .flagsChanged:
            if Self.modifierIsDown(keyCode: keyCode, flags: event.flags) {
                pressedKeys.insert(keyCode)
            } else {
                pressedKeys.remove(keyCode)
            }
        case .leftMouseDown:
            pressedButtons.insert(.left)
        case .leftMouseUp:
            pressedButtons.remove(.left)
        case .rightMouseDown:
            pressedButtons.insert(.right)
        case .rightMouseUp:
            pressedButtons.remove(.right)
        case .otherMouseDown:
            if let button = CGMouseButton(rawValue: UInt32(
                event.getIntegerValueField(.mouseEventButtonNumber)
            )) {
                pressedButtons.insert(button)
            }
        case .otherMouseUp:
            if let button = CGMouseButton(rawValue: UInt32(
                event.getIntegerValueField(.mouseEventButtonNumber)
            )) {
                pressedButtons.remove(button)
            }
        default:
            break
        }
    }

    private func releaseAllNow() {
        let modifierKeyCodes: Set<CGKeyCode> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
        for keyCode in pressedKeys.union(modifierKeyCodes) {
            guard let event = CGEvent(
                keyboardEventSource: source,
                virtualKey: keyCode,
                keyDown: false
            ) else { continue }
            event.flags = []
            postEvent(event, .cghidEventTap)
        }

        let current = CGEvent(source: nil)?.location ?? .zero
        for button in pressedButtons {
            let type: CGEventType
            switch button {
            case .left:
                type = .leftMouseUp
            case .right:
                type = .rightMouseUp
            default:
                type = .otherMouseUp
            }
            if let event = CGEvent(
                mouseEventSource: source,
                mouseType: type,
                mouseCursorPosition: current,
                mouseButton: button
            ) {
                postEvent(event, .cghidEventTap)
            }
        }

        pressedKeys.removeAll()
        pressedButtons.removeAll()
        dragPointerState.reset()
        if let summary = scrollDiagnostics.flush() {
            DeskLinkLogger.shared.info("Scroll injection/end \(summary)")
        }
        scrollDiagnostics = ScrollDiagnostics()
    }

    private static func modifierIsDown(keyCode: CGKeyCode, flags: CGEventFlags) -> Bool {
        switch keyCode {
        case 54, 55:
            return flags.contains(.maskCommand)
        case 56, 60:
            return flags.contains(.maskShift)
        case 57:
            return flags.contains(.maskAlphaShift)
        case 58, 61:
            return flags.contains(.maskAlternate)
        case 59, 62:
            return flags.contains(.maskControl)
        case 63:
            return flags.contains(.maskSecondaryFn)
        default:
            return false
        }
    }

    private static let mouseUpTypes: Set<CGEventType> = [
        .leftMouseUp, .rightMouseUp, .otherMouseUp
    ]

    private static func point(_ point: CGPoint) -> String {
        "(\(String(format: "%.2f", Double(point.x))), \(String(format: "%.2f", Double(point.y))))"
    }
}
