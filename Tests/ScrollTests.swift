import AppKit
import CoreGraphics
import Foundation

/// In-memory transport and production injector, with OS posting replaced by a
/// collecting closure. Never creates a tap or posts physical input.
func runScrollTests() {
    let fields: [CGEventField] = [
        .scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2, .scrollWheelEventDeltaAxis3,
        .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2, .scrollWheelEventPointDeltaAxis3,
        .scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis3,
        .scrollWheelEventRawDeltaAxis1, .scrollWheelEventRawDeltaAxis2,
        .scrollWheelEventAcceleratedDeltaAxis1, .scrollWheelEventAcceleratedDeltaAxis2,
        .scrollWheelEventScrollPhase, .scrollWheelEventMomentumPhase,
        .scrollWheelEventMomentumOptionPhase, .scrollWheelEventIsContinuous, .scrollWheelEventScrollCount
    ]
    func values(_ event: CGEvent) -> [Double] {
        fields.map { event.getDoubleValueField($0) }
    }
    func scroll(y: Int32 = 2, x: Int32 = -1, phase: CGScrollPhase = .changed,
                momentum: Int64 = 0) -> CGEvent {
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                            wheelCount: 3, wheel1: y, wheel2: x, wheel3: 1)!
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: 0.125)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: -0.0625)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis3, value: 0.03125)
        event.setDoubleValueField(.scrollWheelEventRawDeltaAxis1, value: 0.375)
        event.setDoubleValueField(.scrollWheelEventRawDeltaAxis2, value: -0.25)
        event.setDoubleValueField(.scrollWheelEventAcceleratedDeltaAxis1, value: 1.25)
        event.setDoubleValueField(.scrollWheelEventAcceleratedDeltaAxis2, value: -0.5)
        event.setIntegerValueField(.scrollWheelEventScrollCount, value: 3)
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        event.flags = [.maskShift, .maskAlternate]
        event.location = CGPoint(x: -800, y: 1200)
        event.timestamp = 12345678
        return event
    }
    func legacyMessage(_ event: CGEvent) -> ScrollMessage {
        ScrollMessage(
            lineDelta1: Int32(event.getIntegerValueField(.scrollWheelEventDeltaAxis1)),
            lineDelta2: Int32(event.getIntegerValueField(.scrollWheelEventDeltaAxis2)),
            lineDelta3: Int32(event.getIntegerValueField(.scrollWheelEventDeltaAxis3)),
            pointDelta1: Int32(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)),
            pointDelta2: Int32(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)),
            pointDelta3: Int32(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis3)),
            fixedDelta1: event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1),
            fixedDelta2: event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2),
            fixedDelta3: event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis3),
            phase: UInt32(event.getIntegerValueField(.scrollWheelEventScrollPhase)),
            momentumPhase: UInt32(event.getIntegerValueField(.scrollWheelEventMomentumPhase)),
            isContinuous: UInt32(event.getIntegerValueField(.scrollWheelEventIsContinuous)),
            flags: event.flags.rawValue)
    }
    let original = scroll()
    original.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: 123)
    original.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: 456)
    original.setIntegerValueField(.eventTargetUnixProcessID, value: 789)
    let frame = RemoteScrollEvent.frame(for: original)!
    check(frame.kind == .inputEvent, "Scroll uses the existing full-event envelope, not the compact wheel packet")
    let decoded = CGEvent(withDataAllocator: nil, data: frame.payload as CFData)!
    check(values(decoded) == values(original), "All public scroll deltas, phases, momentum and count survive serialization")
    check(decoded.timestamp == original.timestamp && decoded.flags == original.flags,
          "Scroll capture does not rewrite timestamps or modifiers")
    check(decoded.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1) == 0.125,
          "Sub-line fixed-point precision is not rounded to an integer")
    check(frame.payload.count < AppConstants.maximumFrameSize, "Full scroll fits the existing transport limit")
    print("Scroll fixture serialized bytes: \(frame.payload.count); legacy packet: \(legacyMessage(original).encoded.count)")

    let received = NSEvent(cgEvent: decoded)!
    let captured = NSEvent(cgEvent: original)!
    check(received.scrollingDeltaY == captured.scrollingDeltaY
          && received.scrollingDeltaX == captured.scrollingDeltaX
          && received.hasPreciseScrollingDeltas == captured.hasPreciseScrollingDeltas
          && received.phase == captured.phase,
          "AppKit sees the same precise deltas and phase after transport")
    let localLocation = CGPoint(x: 360, y: 240)
    RemoteScrollEvent.retarget(decoded, location: localLocation, timestamp: 987654321)
    check(decoded.location == localLocation && decoded.timestamp == 987654321,
          "Scroll is retargeted to the main Mac pointer and local clock")
    check(decoded.getIntegerValueField(.mouseEventWindowUnderMousePointer) == 0
          && decoded.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent) == 0
          && decoded.getIntegerValueField(.eventTargetUnixProcessID) == 0,
          "Companion window and process identifiers are not reused on the main Mac")
    check(values(decoded) == values(original) && decoded.flags == original.flags,
          "Local retargeting leaves all scroll fields and modifiers intact")

    check(RemoteScrollEvent.postingLocation(for: original) == .cgSessionEventTap,
          "Precise remote scroll skips physical-mouse HID filters")
    let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .line,
                        wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0)!
    check(RemoteScrollEvent.postingLocation(for: wheel) == .cghidEventTap,
          "Discrete wheel input retains its existing HID injection policy")
    let keyboard = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
    check(RemoteScrollEvent.frame(for: keyboard) == nil
          && RemoteScrollEvent.postingLocation(for: keyboard) == .cghidEventTap,
          "Scroll handling cannot reclassify keyboard events")
    let ending = scroll(y: 0, x: 0, phase: .ended)
    ending.setIntegerValueField(.scrollWheelEventIsContinuous, value: 0)
    check(RemoteScrollEvent.postingLocation(for: ending) == .cgSessionEventTap,
          "A phase-only ending stays on the same session path")

    var posted: [(CGEvent, CGEventTapLocation)] = []
    let injector = EventInjector { event, tap in
        posted.append((CGEvent(withDataAllocator: nil, data: event.data!)!, tap))
    }
    injector.post(flattenedEvent: frame.payload)
    check(posted.count == 1 && posted[0].1 == .cgSessionEventTap,
          "Production full-event injector posts precise scroll at the session tap")
    check(values(posted[0].0) == values(original),
          "Production injector preserves the serialized scroll fields end to end")
    check(posted[0].0.timestamp != original.timestamp
          && posted[0].0.getIntegerValueField(.eventTargetUnixProcessID) == 0,
          "Production injector applies local timing and routing")
    let legacy = ScrollMessage(data: legacyMessage(original).encoded)!
    injector.post(scroll: legacy)
    check(posted.count == 2 && posted[1].1 == .cgSessionEventTap,
          "Older compact-scroll clients also receive the HID-filter isolation")
    check(posted[1].0.getDoubleValueField(.scrollWheelEventRawDeltaAxis1) == 0
          && posted[1].0.getIntegerValueField(.scrollWheelEventScrollCount) == 0
          && posted[0].0.getDoubleValueField(.scrollWheelEventRawDeltaAxis1) == 0.375
          && posted[0].0.getIntegerValueField(.scrollWheelEventScrollCount) == 3,
          "Regression fixture demonstrates metadata lost by compact scroll and retained by full scroll")
    injector.post(scroll: legacyMessage(wheel))
    check(posted.last!.1 == .cghidEventTap, "Production legacy wheel injection is unchanged")
    injector.post(flattenedEvent: keyboard.data! as Data)
    check(posted.last!.0.type == .keyDown && posted.last!.1 == .cghidEventTap,
          "Production keyboard injection is unchanged")
    let beforeMalformed = posted.count
    injector.post(flattenedEvent: Data())
    check(posted.count == beforeMalformed, "Malformed input is not posted")

    // Exercise a full slow/fast/reversed scroll with zero-delta boundaries and
    // momentum, through fragmented frames, preserving order and every event.
    var sequence: [CGEvent] = []
    for (index, delta) in [0, 1, 2, 9, 18, 3, -1, -4, 0].enumerated() {
        sequence.append(scroll(y: Int32(delta), x: Int32(-delta),
            phase: index == 0 ? .began : index == 8 ? .ended : .changed))
    }
    for (index, delta) in [8, 4, 1, 0].enumerated() {
        sequence.append(scroll(y: Int32(delta), x: 0, phase: CGScrollPhase(rawValue: 0)!,
                               momentum: index == 0 ? 1 : index == 3 ? 4 : 2))
    }
    let boundary = CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                           wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0)!
    boundary.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(CGScrollPhase.cancelled.rawValue))
    sequence.append(boundary)
    let stream = sequence.reduce(into: Data()) { $0.append(RemoteScrollEvent.frame(for: $1)!.encoded()) }
    let decoder = FrameDecoder()
    var frames: [WireFrame] = []
    for start in stride(from: 0, to: stream.count, by: 17) {
        frames += try! decoder.append(stream.subdata(in: start..<min(start + 17, stream.count)))
    }
    check(frames.count == sequence.count, "Fragmented TCP preserves every scroll event, including zero-delta boundaries")
    posted.removeAll()
    for frame in frames { injector.post(flattenedEvent: frame.payload) }
    check(posted.count == sequence.count && zip(posted, sequence).allSatisfy { values($0.0.0) == values($0.1) },
          "Slow, fast, diagonal, reverse and momentum scroll survive the production path in order")
    check(posted.allSatisfy { $0.1 == .cgSessionEventTap },
          "The entire trackpad gesture, including cancelled/end markers, uses one injection layer")
    check(RemoteWakeIntent.shouldWake(kind: .inputEvent, payload: frames[1].payload),
          "A real full-fidelity scroll still requests wake")
    check(!RemoteWakeIntent.shouldWake(kind: .inputEvent, payload: frames[9].payload)
          && !RemoteWakeIntent.shouldWake(kind: .inputEvent, payload: frames.last!.payload),
          "Full-fidelity momentum and cancelled markers do not undo sleep")

    var diagnostics = ScrollDiagnostics()
    var reports: [String] = []
    for index in 0..<1000 {
        if let report = diagnostics.record(original, now: Double(index) / 120) { reports.append(report) }
    }
    check(reports.count == ScrollDiagnostics.maximumReports && diagnostics.flush() == nil,
          "Scroll diagnostics are capped at four 120-event reports per session")
    check(reports[0].contains("events=120 precise=120 phased=120")
          && reports[0].contains("arrivalGapMaxMs=8.3333"),
          "Diagnostics report precise-event counts and arrival gaps without input content")
    diagnostics = ScrollDiagnostics()
    _ = diagnostics.record(original, now: 1)
    check(diagnostics.flush()?.contains("events=1") == true && diagnostics.flush() == nil,
          "Disconnect flushes one partial diagnostic batch without duplication")
    // Releases are collected by the same test seam; no OS events are injected.
    injector.releaseAll()
}
