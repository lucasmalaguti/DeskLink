import AppKit
import CoreGraphics
import Foundation
import IOKit.hidsystem

/// Uses serialized in-memory events only; never posts input or requests display sleep.
func runWakeIntentTests() {
    func payload(_ type: CGEventType, configure: (CGEvent) -> Void = { _ in }) -> Data {
        let event = CGEvent(source: nil)!
        event.type = type
        event.flags = []
        configure(event)
        return event.data! as Data
    }
    func wakes(_ type: CGEventType, configure: (CGEvent) -> Void = { _ in }) -> Bool {
        RemoteWakeIntent.shouldWake(kind: .inputEvent, payload: payload(type, configure: configure))
    }
    func scroll(phase: UInt32 = 0, momentum: UInt32 = 0, delta: Double = 1) -> Data {
        ScrollMessage(lineDelta1: 0, lineDelta2: 0, lineDelta3: 0,
            pointDelta1: 0, pointDelta2: 0, pointDelta3: 0,
            fixedDelta1: delta, fixedDelta2: 0, fixedDelta3: 0,
            phase: phase, momentumPhase: momentum, isContinuous: 1, flags: 0).encoded
    }
    check(wakes(.keyDown), "A fresh key-down requests wake")
    check(!wakes(.keyUp), "Key release cannot undo a sleep request")
    check(!wakes(.keyDown) { $0.setIntegerValueField(.keyboardEventAutorepeat, value: 1) },
          "A key held before sleep cannot wake through auto-repeat")
    check(wakes(.flagsChanged) {
        $0.setIntegerValueField(.keyboardEventKeycode, value: 56)
        $0.flags = CGEventFlags(rawValue: CGEventFlags.maskShift.rawValue | UInt64(NX_DEVICELSHIFTKEYMASK))
    }, "A physical left-Shift press requests wake")
    check(!wakes(.flagsChanged) {
        $0.setIntegerValueField(.keyboardEventKeycode, value: 56)
        $0.flags = CGEventFlags(rawValue: CGEventFlags.maskShift.rawValue | UInt64(NX_DEVICERSHIFTKEYMASK))
    }, "Releasing left Shift while right Shift remains held does not wake")
    check(!wakes(.flagsChanged) {
        $0.setIntegerValueField(.keyboardEventKeycode, value: 55)
        $0.flags = .maskCommand
    }, "Ambiguous modifier flags are not guessed to be a fresh press")
    check(wakes(.leftMouseDown) && wakes(.rightMouseDown) && wakes(.otherMouseDown),
          "Fresh mouse-button presses request wake")
    check(!wakes(.leftMouseUp) && !wakes(.rightMouseUp) && !wakes(.otherMouseUp),
          "Mouse-button releases do not wake")
    check(!wakes(.mouseMoved), "A zero-delta serialized pointer event does not wake")
    check(wakes(.mouseMoved) { $0.setIntegerValueField(.mouseEventDeltaX, value: -1) },
          "Real serialized pointer motion requests wake")
    check(!wakes(.leftMouseDragged), "Stationary drag feedback does not wake")
    let compact = PointerMoveMessage(eventType: CGEventType.mouseMoved.rawValue, deltaX: 1, deltaY: 0, flags: 0, button: 0)
    check(RemoteWakeIntent.shouldWake(kind: .pointerMove, payload: compact.encoded), "Real compact pointer motion requests wake")
    let zero = PointerMoveMessage(eventType: CGEventType.mouseMoved.rawValue, deltaX: 0, deltaY: 0, flags: 0, button: 0)
    check(!RemoteWakeIntent.shouldWake(kind: .pointerMove, payload: zero.encoded), "Zero-delta compact pointer motion does not wake")
    let release = PointerMoveMessage(eventType: CGEventType.leftMouseUp.rawValue, deltaX: 4, deltaY: 0, flags: 0, button: 0)
    check(!RemoteWakeIntent.shouldWake(kind: .pointerMove, payload: release.encoded), "A compact release with residual movement cannot wake")
    check(RemoteWakeIntent.shouldWake(kind: .scroll, payload: scroll()), "A fresh wheel scroll requests wake")
    check(RemoteWakeIntent.shouldWake(kind: .scroll, payload: scroll(phase: CGScrollPhase.changed.rawValue)),
          "A real trackpad scroll change requests wake")
    check(!RemoteWakeIntent.shouldWake(kind: .scroll, payload: scroll(delta: 0)), "Zero-delta scroll does not wake")
    for phase in [CGScrollPhase.ended, .cancelled, .mayBegin] {
        check(!RemoteWakeIntent.shouldWake(kind: .scroll, payload: scroll(phase: phase.rawValue)),
              "Non-active CG scroll phase \(phase.rawValue) cannot wake")
    }
    for phase: UInt32 in [1, 2, 3] {
        check(!RemoteWakeIntent.shouldWake(kind: .scroll, payload: scroll(momentum: phase)),
              "Scroll momentum phase \(phase) cannot wake")
    }
    check(!RemoteWakeIntent.shouldWake(kind: .scroll, payload: scroll(delta: .nan)), "Non-finite scroll data is rejected")
    check(!wakes(.scrollWheel) {
        $0.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 3)
        $0.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 1)
    }, "Legacy serialized scroll momentum cannot bypass the wake filter")
    for kind: WireKind in [.dragDiagnostic, .releaseAll, .goodbye, .videoFrame, .powerState, .wake, .suspendInput] {
        check(!RemoteWakeIntent.shouldWake(kind: kind, payload: payload(.keyDown)),
              "Non-input wire message \(kind.rawValue) cannot wake")
    }
    check(!RemoteWakeIntent.shouldWake(kind: .inputEvent, payload: Data()), "Empty serialized input is rejected")
    check(!RemoteWakeIntent.shouldWake(kind: .pointerMove, payload: Data([1])), "Malformed pointer payload is rejected")
    check(!RemoteWakeIntent.shouldWake(kind: .scroll, payload: Data([1])), "Malformed scroll payload is rejected")
    check(!wakes(CGEventType(rawValue: UInt32(NSEvent.EventType.endGesture.rawValue))!),
          "An end-gesture marker cannot wake")
}
