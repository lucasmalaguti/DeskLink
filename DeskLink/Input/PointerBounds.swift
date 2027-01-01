import CoreGraphics

enum PointerBounds {
    /// Clip motion at the first real desktop edge. Nearest-screen projection alone
    /// would jump upward onto an offset monitor when moving along the lower edge.
    static func move(from origin: CGPoint, delta: CGPoint, screens: [CGRect]) -> CGPoint {
        let valid = screens.filter { !$0.isEmpty && !$0.isInfinite && !$0.isNull }
        let start = constrain(origin, to: valid)
        let target = CGPoint(x: start.x + delta.x, y: start.y + delta.y)
        guard !valid.isEmpty, delta.x.isFinite, delta.y.isFinite else { return constrain(target, to: valid) }
        var intervals: [(low: CGFloat, high: CGFloat, screen: CGRect)] = []
        for rect in valid {
            var low: CGFloat = 0
            var high: CGFloat = 1
            var intersects = true
            for (p, d, minimum, maximum) in [(start.x, delta.x, rect.minX, rect.maxX),
                                             (start.y, delta.y, rect.minY, rect.maxY)] {
                if d == 0 {
                    if p < minimum || p >= maximum { intersects = false; break }
                } else {
                    let a = (minimum - p) / d, b = (maximum - p) / d
                    low = max(low, min(a, b))
                    high = min(high, max(a, b))
                }
            }
            if intersects, low <= high { intervals.append((low, high, rect)) }
        }
        intervals.sort { $0.low < $1.low }
        var covered: CGFloat = 0
        var last = valid.first(where: { $0.contains(start) }) ?? valid[0]
        for interval in intervals {
            if interval.low > covered + 0.000001 { break }
            if interval.high >= covered {
                covered = interval.high
                last = interval.screen
            }
        }
        if covered >= 1 { return constrain(target, to: valid) }
        return constrain(target, to: [last])
    }

    /// Use the union of individual screens, not its bounding rectangle (which contains gaps).
    static func constrain(_ point: CGPoint, to screens: [CGRect]) -> CGPoint {
        let valid = screens.filter { !$0.isEmpty && !$0.isInfinite && !$0.isNull }
        guard point.x.isFinite, point.y.isFinite else { return valid.first?.origin ?? .zero }
        if valid.contains(where: { $0.contains(point) }) { return point }
        return valid.map { rect in
            CGPoint(x: min(max(point.x, rect.minX), rect.maxX - 1),
                    y: min(max(point.y, rect.minY), rect.maxY - 1))
        }.min { a, b in
            hypot(a.x - point.x, a.y - point.y) < hypot(b.x - point.x, b.y - point.y)
        } ?? point
    }

    static func currentScreens() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return [] }
        return displays.prefix(Int(count)).map(CGDisplayBounds)
    }
}
