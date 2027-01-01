import CoreGraphics
import Foundation

enum RemoteScrollEvent {
    static func frame(for event: CGEvent) -> WireFrame? {
        guard event.type == .scrollWheel, let data = event.data else { return nil }
        // Use the existing full-event envelope, understood by older receivers.
        // The compact ScrollMessage omits raw/accelerated deltas and scroll count.
        // Do not resample, round, coalesce or synthesize momentum here.
        return WireFrame(kind: .inputEvent, payload: data as Data)
    }

    static func postingLocation(for event: CGEvent) -> CGEventTapLocation {
        guard event.type == .scrollWheel else { return .cghidEventTap }
        let isTrackpadScroll = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            || event.getIntegerValueField(.scrollWheelEventScrollPhase) != 0
            || event.getIntegerValueField(.scrollWheelEventMomentumPhase) != 0
        // Capture is already at the session layer on the companion. Sending precise
        // scroll back through the main Mac's HID taps lets physical-mouse utilities
        // apply acceleration/fixed steps a second time, sometimes using the last
        // local mouse's profile. Keep wheel mice and all other input unchanged.
        return isTrackpadScroll ? .cgSessionEventTap : .cghidEventTap
    }

    static func retarget(_ event: CGEvent, location: CGPoint, timestamp: CGEventTimestamp) {
        precondition(event.type == .scrollWheel)
        event.location = location
        event.timestamp = timestamp
        // These identifiers belong to the companion, not the main Mac. Let the local
        // WindowServer select the window under the local cursor.
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: 0)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: 0)
        event.setIntegerValueField(.eventTargetUnixProcessID, value: 0)
    }
}

/// Bounded, numeric-only diagnostics on each side of the connection. No key,
/// application, window or screen contents. Call only on the owning input queue.
/// Fixed event-count batches can be compared across the two Macs.
struct ScrollDiagnostics {
    static let eventsPerReport = 120
    static let maximumReports = 4

    private var reports = 0
    private var count = 0
    private var precise = 0
    private var phased = 0
    private var momentum = 0
    private var zeroDelta = 0
    private var sumX = 0.0
    private var sumY = 0.0
    private var fixedX = 0.0
    private var fixedY = 0.0
    private var minimumStep = Double.infinity
    private var maximumStep = 0.0
    private var lastArrival: TimeInterval?
    private var maxArrivalGap = 0.0

    mutating func record(_ event: CGEvent,
                         now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String? {
        guard event.type == .scrollWheel, reports < Self.maximumReports else { return nil }
        let x = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2)
        let y = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
        let fx = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2)
        let fy = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        guard [x, y, fx, fy].allSatisfy(\.isFinite) else { return nil }
        count += 1
        if event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 { precise += 1 }
        if event.getIntegerValueField(.scrollWheelEventScrollPhase) != 0 { phased += 1 }
        if event.getIntegerValueField(.scrollWheelEventMomentumPhase) != 0 { momentum += 1 }
        if x == 0 && y == 0 && fx == 0 && fy == 0 { zeroDelta += 1 }
        sumX += x
        sumY += y
        fixedX += fx
        fixedY += fy
        for step in [abs(x), abs(y)] where step > 0 {
            minimumStep = min(minimumStep, step)
            maximumStep = max(maximumStep, step)
        }
        if let lastArrival {
            maxArrivalGap = max(maxArrivalGap, max(0, now - lastArrival))
        }
        lastArrival = now
        return count == Self.eventsPerReport ? flush() : nil
    }

    mutating func flush() -> String? {
        guard count > 0, reports < Self.maximumReports else { return nil }
        let result = "batch=\(reports + 1) events=\(count) precise=\(precise) "
            + "phased=\(phased) momentum=\(momentum) zero=\(zeroDelta) "
            + "pointSum=(\(format(sumX)),\(format(sumY))) "
            + "fixedSum=(\(format(fixedX)),\(format(fixedY))) "
            + "pointStepMinMax=(\(format(minimumStep.isFinite ? minimumStep : 0)),\(format(maximumStep))) "
            + "arrivalGapMaxMs=\(format(maxArrivalGap * 1000))"
        let completedReports = reports + 1
        self = ScrollDiagnostics()
        reports = completedReports
        return result
    }

    private func format(_ value: Double) -> String {
        String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}
