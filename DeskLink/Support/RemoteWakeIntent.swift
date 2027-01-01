import AppKit
import CoreGraphics
import Foundation
import IOKit.hidsystem

/// Classifies fresh, physical input without posting events or changing power state.
/// Releases, scroll momentum and diagnostic traffic must not undo a sleep request.
enum RemoteWakeIntent {
    static func shouldWake(kind: WireKind, payload: Data) -> Bool {
        switch kind {
        case .pointerMove:
            guard let move = PointerMoveMessage(data: payload),
                  isPointerMotion(move.eventType) else { return false }
            return move.deltaX != 0 || move.deltaY != 0
        case .scroll:
            guard let scroll = ScrollMessage(data: payload) else { return false }
            return isActiveScroll(phase: scroll.phase, momentum: scroll.momentumPhase,
                deltas: [Double(scroll.lineDelta1), Double(scroll.lineDelta2), Double(scroll.lineDelta3),
                         Double(scroll.pointDelta1), Double(scroll.pointDelta2), Double(scroll.pointDelta3),
                         scroll.fixedDelta1, scroll.fixedDelta2, scroll.fixedDelta3])
        case .inputEvent:
            guard let event = CGEvent(withDataAllocator: nil, data: payload as CFData) else { return false }
            return shouldWake(event)
        default:
            return false
        }
    }

    private static func shouldWake(_ event: CGEvent) -> Bool {
        switch event.type {
        case .keyDown:
            return event.getIntegerValueField(.keyboardEventAutorepeat) == 0
        case .flagsChanged:
            return isModifierPress(event)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            return true
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return event.getIntegerValueField(.mouseEventDeltaX) != 0 ||
                   event.getIntegerValueField(.mouseEventDeltaY) != 0
        case .scrollWheel:
            return isActiveScroll(
                phase: UInt32(truncatingIfNeeded: event.getIntegerValueField(.scrollWheelEventScrollPhase)),
                momentum: UInt32(truncatingIfNeeded: event.getIntegerValueField(.scrollWheelEventMomentumPhase)),
                deltas: [.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2, .scrollWheelEventDeltaAxis3,
                         .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2,
                         .scrollWheelEventPointDeltaAxis3, .scrollWheelEventFixedPtDeltaAxis1,
                         .scrollWheelEventFixedPtDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis3]
                    .map { event.getDoubleValueField($0) })
        default:
            return isActiveGestureOrMediaKey(event)
        }
    }

    private static func isPointerMotion(_ type: UInt32) -> Bool {
        [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
            .contains { $0.rawValue == type }
    }

    private static func isActiveScroll(phase: UInt32, momentum: UInt32, deltas: [Double]) -> Bool {
        // These are CGScrollPhase values, not NSEventPhase (their bit layouts differ).
        let active = phase == 0 || phase == CGScrollPhase.began.rawValue || phase == CGScrollPhase.changed.rawValue
        return active && momentum == 0 && deltas.allSatisfy(\.isFinite) && deltas.contains { $0 != 0 }
    }

    private static func isModifierPress(_ event: CGEvent) -> Bool {
        let key = event.getIntegerValueField(.keyboardEventKeycode)
        let mask: UInt64
        switch key {
        case 54: mask = UInt64(NX_DEVICERCMDKEYMASK)
        case 55: mask = UInt64(NX_DEVICELCMDKEYMASK)
        case 56: mask = UInt64(NX_DEVICELSHIFTKEYMASK)
        case 58: mask = UInt64(NX_DEVICELALTKEYMASK)
        case 59: mask = UInt64(NX_DEVICELCTLKEYMASK)
        case 60: mask = UInt64(NX_DEVICERSHIFTKEYMASK)
        case 61: mask = UInt64(NX_DEVICERALTKEYMASK)
        case 62: mask = UInt64(NX_DEVICERCTLKEYMASK)
        case 63: mask = CGEventFlags.maskSecondaryFn.rawValue
        default: return false
        }
        // Device-independent Shift/Command flags alone cannot distinguish releasing
        // one side while the opposite side is held. Do not guess in that case.
        return event.flags.rawValue & mask != 0
    }

    private static func isActiveGestureOrMediaKey(_ event: CGEvent) -> Bool {
        let types: [NSEvent.EventType] = [.magnify, .rotate, .swipe, .smartMagnify, .pressure, .systemDefined]
        guard types.contains(where: { UInt32($0.rawValue) == event.type.rawValue }),
              let native = NSEvent(cgEvent: event) else { return false }
        if native.type == .systemDefined {
            guard native.subtype.rawValue == 8 else { return false } // Auxiliary/media keys.
            let flags = (native.data1 & 0xffff)
            return ((flags >> 8) & 0xff) == 0x0a && (flags & 1) == 0 // Key down, not repeat.
        }
        guard native.phase.isEmpty || native.phase == .began || native.phase == .changed else { return false }
        switch native.type {
        case .magnify: return native.magnification.isFinite && native.magnification != 0
        case .rotate: return native.rotation.isFinite && native.rotation != 0
        case .swipe: return native.deltaX.isFinite && native.deltaY.isFinite && (native.deltaX != 0 || native.deltaY != 0)
        case .smartMagnify: return true // A discrete double-tap, not a gesture boundary.
        case .pressure: return native.pressure.isFinite && native.pressure > 0
        default: return false
        }
    }
}
