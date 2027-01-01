import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation

enum VideoQualityProfile: String, Codable, CaseIterable, Identifiable {
    case responsive
    case balanced
    case quality
    case wifi
    case wifiLight
    case wifiMinimum

    var id: String { rawValue }

    var title: String {
        switch self {
        case .responsive: return "Smoothest"
        case .balanced: return "Balanced"
        case .quality: return "Best quality"
        case .wifi: return "Wi‑Fi, standard"
        case .wifiLight: return "Wi‑Fi, light"
        case .wifiMinimum: return "Wi‑Fi, minimum"
        }
    }

    /// Complete frames are the largest burst on the link. Over Wi-Fi they are sent
    /// when the companion asks for one, instead of every two seconds.
    var isForWiFi: Bool {
        switch self {
        case .responsive, .balanced, .quality: return false
        case .wifi, .wifiLight, .wifiMinimum: return true
        }
    }

    var maximumFrameRate: Double {
        switch self {
        case .responsive, .balanced, .quality: return 120
        case .wifi, .wifiLight: return 60
        case .wifiMinimum: return 30
        }
    }

    /// Only the transmitted image shrinks. The main Mac's desktop keeps its size, so
    /// changing profiles never rearranges windows.
    var imageScale: Double {
        switch self {
        case .responsive, .balanced, .quality, .wifi: return 1
        case .wifiLight: return 0.75
        case .wifiMinimum: return 0.5
        }
    }

    var detail: String {
        switch self {
        case .responsive: return "The fastest response, with more compression. Up to 120 frames per second."
        case .balanced: return "A balance of response and detail. Up to 120 frames per second."
        case .quality: return "The cleanest image. Up to 120 frames per second."
        case .wifi: return "The whole image at up to 60 frames per second. Uses about 5 Mbit/s."
        case .wifiLight: return "For a weaker signal: text is a little softer. Uses about 3 Mbit/s."
        case .wifiMinimum: return "For a poor signal: small text is blurry, at up to 30 frames per second. Uses about 1.5 Mbit/s."
        }
    }

    func bitRate(forPixelWidth width: Int, height: Int, refreshRate: Double = 60) -> Int {
        let pixels = max(width * height, 1)
        let bitsPerPixelPerSecond: Double
        switch self {
        case .responsive: bitsPerPixelPerSecond = 4.0
        case .balanced: bitsPerPixelPerSecond = 6.5
        case .quality: bitsPerPixelPerSecond = 10.0
        case .wifi, .wifiLight: bitsPerPixelPerSecond = 2.0
        case .wifiMinimum: bitsPerPixelPerSecond = 4.4
        }
        // Keep the previous quality per frame when moving from 60 to 120 Hz.
        let rate = refreshRate.isFinite && refreshRate > 0 ? min(refreshRate, 120) : 60
        let wanted = Int(Double(pixels) * bitsPerPixelPerSecond * rate / 60)
        switch self {
        case .responsive, .balanced, .quality: return max(wanted, 8_000_000)
        case .wifi: return min(max(wanted, 2_000_000), 8_000_000)
        case .wifiLight: return min(max(wanted, 1_500_000), 4_000_000)
        case .wifiMinimum: return min(max(wanted, 1_000_000), 2_000_000)
        }
    }
}

struct DisplayRequest: Codable, Equatable {
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double
    let quality: VideoQualityProfile
    /// Native pixels of the companion's panel, sent only when the user asked for a sharp
    /// image. An older main Mac ignores both and sends the ordinary one.
    var sharpWidth: Int? = nil
    var sharpHeight: Int? = nil
    /// This companion can put together an image sent in two halves.
    var sharpHalves: Bool? = nil

    /// Use the same panel for negotiation and presentation, even when the
    /// controls are on an external monitor attached to the companion.
    static func preferredClientScreen() -> NSScreen? {
        let numberKey = NSDeviceDescriptionKey("NSScreenNumber")
        return NSScreen.screens.first(where: { screen in
            guard let number = screen.deviceDescription[numberKey] as? NSNumber else { return false }
            return CGDisplayIsBuiltin(number.uint32Value) != 0
        }) ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// CGDisplayMode may report zero/a nominal rate for a variable-refresh
    /// panel. AppKit's refresh range identifies ProMotion without treating
    /// every unknown (zero-Hz) mode as a 60-Hz display. Fixed modes stay fixed.
    static func preferredRefreshRate(modeRate: Double, maximumFPS: Int,
                                     minimumInterval: TimeInterval,
                                     maximumInterval: TimeInterval) -> Double {
        let validMinimum = minimumInterval.isFinite && minimumInterval > 0
        let variable = validMinimum && maximumInterval.isFinite
            && maximumInterval > minimumInterval * 1.01
        let intervalRate = validMinimum ? 1 / minimumInterval : 0
        let capability = maximumFPS > 1 ? Double(maximumFPS) : intervalRate
        let requested: Double
        if variable && capability > 1 { requested = capability }
        else if modeRate.isFinite && modeRate > 1 { requested = modeRate }
        else if capability.isFinite && capability > 1 { requested = capability }
        else { requested = 60 }
        return min(max(requested, 1), 120)
    }

    var summary: String {
        "\(pixelWidth) × \(pixelHeight) at \(Int(refreshRate.rounded())) Hz"
    }

    /// The main Mac draws its desktop with twice the pixels and sends one for each pixel
    /// of the panel. Windows and text keep their size; only the detail increases.
    var isSharp: Bool { sharpSize != nil }

    private var sharpSize: (width: Int, height: Int)? {
        guard !quality.isForWiFi, let width = sharpWidth, let height = sharpHeight,
              width > pixelWidth, height > pixelHeight, width <= pixelWidth * 2, height <= pixelHeight * 2,
              width % 2 == 0, height % 2 == 0, max(pixelWidth, pixelHeight) * 2 <= 8_192 else { return nil }
        return (width, height)
    }

    /// One encoder sustains about 77 sharp images per second; two halves at the same time, 120.
    var isSplit: Bool { isSharp && sharpHalves == true && refreshRate > 61 }

    var withoutHalves: DisplayRequest {
        var result = self
        result.sharpHalves = nil
        return result
    }

    var withoutSharpness: DisplayRequest {
        DisplayRequest(pixelWidth: pixelWidth, pixelHeight: pixelHeight, refreshRate: refreshRate, quality: quality)
    }

    // What is transmitted. The virtual monitor itself keeps pixelWidth/Height/refreshRate.
    var videoRefreshRate: Double { min(refreshRate, isSharp && !isSplit ? 60 : quality.maximumFrameRate) }
    var videoWidth: Int { sharpSize?.width ?? scaled(pixelWidth) }
    var videoHeight: Int { sharpSize?.height ?? scaled(pixelHeight) }

    private func scaled(_ pixels: Int) -> Int {
        guard quality.imageScale < 1 else { return pixels }
        return max(2, Int((Double(pixels) * quality.imageScale / 2).rounded()) * 2) // H.264 needs even sizes.
    }

    var videoSummary: String {
        guard videoWidth != pixelWidth || videoRefreshRate != refreshRate else { return summary }
        return "\(summary); image sent as \(videoWidth) × \(videoHeight) at \(Int(videoRefreshRate.rounded())) fps"
    }

    /// An exact interval ties with the monitor's updates and any jitter skips one more:
    /// 107 fps instead of 119 in tests. Slightly less still selects the same updates.
    var captureFrameInterval: CMTime {
        CMTime(seconds: 0.9 / videoRefreshRate, preferredTimescale: 600_000)
    }

    /// The format the encoder works in; converting a sharp image there would double its time.
    var capturePixelFormat: OSType {
        isSharp ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA
    }

    func keyFrameSeconds(onRequest: Bool) -> Double { onRequest && quality.isForWiFi ? 30 : 2 }

    func keyFrameInterval(onRequest: Bool) -> Int {
        max(1, Int((videoRefreshRate * keyFrameSeconds(onRequest: onRequest)).rounded(.up)))
    }

    func matchesMode(width: Int, height: Int, refreshRate: Double) -> Bool {
        width == pixelWidth && height == pixelHeight && refreshRate.isFinite
            && refreshRate > 0 && abs(refreshRate - self.refreshRate) < 0.5
    }

    /// A sharp monitor has the same size in points and twice the pixels.
    func matchesMode(width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, refreshRate: Double) -> Bool {
        guard isSharp else { return matchesMode(width: pixelWidth, height: pixelHeight, refreshRate: refreshRate) }
        return matchesMode(width: width, height: height, refreshRate: refreshRate)
            && pixelWidth == self.pixelWidth * 2 && pixelHeight == self.pixelHeight * 2
    }
}

struct VideoStreamConfiguration: Codable {
    static let h264 = "h264-avcc"
    static let hevc = "hevc-hvcc" // Only for a sharp image, which only newer companions request.

    let codec: String
    let pixelWidth: Int
    let pixelHeight: Int
    let parameterSets: [Data]
    var refreshRate: Double? = nil
    /// Only for an image sent in two halves: `parameterSets` then belongs to the upper one.
    var topHeight: Int? = nil
    var bottomParameterSets: [Data]? = nil

    func hasSameFormat(as other: VideoStreamConfiguration) -> Bool {
        codec == other.codec && pixelWidth == other.pixelWidth && pixelHeight == other.pixelHeight
            && parameterSets == other.parameterSets && topHeight == other.topHeight
            && bottomParameterSets == other.bottomParameterSets
    }
}

/// Rates from AVFoundation's cumulative counters, NOT from enqueue calls or
/// display-link callbacks. A flush/counter reset invalidates the baseline.
struct VideoRendererMeter {
    private var previous: (time: TimeInterval, total: Int, dropped: Int, corrupted: Int)?

    mutating func sample(now: TimeInterval, total: Int, dropped: Int, corrupted: Int) -> String? {
        guard now.isFinite, total >= 0, dropped >= 0, corrupted >= 0, dropped <= total else {
            previous = nil
            return nil
        }
        defer { previous = (now, total, dropped, corrupted) }
        guard let last = previous, now > last.time, total >= last.total,
              dropped >= last.dropped, corrupted >= last.corrupted else { return nil }
        let frames = total - last.total
        let drops = dropped - last.dropped
        guard drops <= frames else { return nil }
        return String(format: "AVFoundation: %.1f fps without drops | dropped: %d | corrupted: %d | sample %.1f s",
                      Double(frames - drops) / (now - last.time), drops, corrupted - last.corrupted, now - last.time)
    }
}

/// Decides whether another frame may be encoded. The local TCP stack accepts far
/// more than a slow link delivers: when Wi-Fi pauses, old images, and the pointer
/// drawn in them, would queue ahead of the current one. Counting what the companion
/// has really received keeps that queue short at any quality.
struct VideoFlow {
    let confirmsDelivery: Bool
    let limit: Int
    private var sending = 0
    private var departures: [TimeInterval] = []

    init(confirmsDelivery: Bool = false, refreshRate: Double = 60) {
        self.confirmsDelivery = confirmsDelivery
        limit = max(1, Int((refreshRate / 40).rounded())) // 120 fps: 3; 60 fps: 2; 30 fps: 1.
    }

    var isFull: Bool { sending >= 2 || departures.count >= limit }

    mutating func begin() { sending += 1 }
    mutating func depart(now: TimeInterval) { if confirmsDelivery { departures.append(now) } }
    /// Accepted by the local network stack, or abandoned by the encoder.
    mutating func finish() { sending = max(sending - 1, 0) }
    /// Time from sending to the companion's receipt; nil for one from a previous stream.
    mutating func deliver(now: TimeInterval) -> TimeInterval? {
        departures.isEmpty ? nil : now - departures.removeFirst()
    }
}

/// Aggregate diagnostics only; no frame content or input events are retained.
/// Capture is demand-driven, so an idle desktop can legitimately be below target.
struct VideoCadenceMeter {
    private var start: TimeInterval?
    private var captured = 0
    private var skipped = 0
    private var encoded = 0
    private var sent = 0
    private var deliveries = 0
    private var deliveryTotal: TimeInterval = 0
    private var slowestDelivery: TimeInterval = 0

    mutating func recordDelivery(_ seconds: TimeInterval) {
        deliveries += 1
        deliveryTotal += seconds
        slowestDelivery = max(slowestDelivery, seconds)
    }
    mutating func recordCapture(skipped: Bool) {
        captured += 1
        if skipped { self.skipped += 1 }
    }
    mutating func recordEncoded() { encoded += 1 }
    mutating func recordSent() { sent += 1 }

    mutating func reportIfDue(now: TimeInterval, interval: TimeInterval = 10) -> String? {
        guard let start else { self.start = now; return nil }
        let elapsed = now - start
        guard elapsed >= interval else { return nil }
        var message = String(format: "captured=%.1f fps; encoded=%.1f fps; sent=%.1f fps; queue drops=%d; window=%.1f s",
                             Double(captured) / elapsed, Double(encoded) / elapsed,
                             Double(sent) / elapsed, skipped, elapsed)
        self.start = now
        if deliveries > 0 {
            message += String(format: "; delivery=%.0f ms (worst %.0f ms)",
                              deliveryTotal / Double(deliveries) * 1000, slowestDelivery * 1000)
        }
        captured = 0; skipped = 0; encoded = 0; sent = 0
        deliveries = 0; deliveryTotal = 0; slowestDelivery = 0
        return message
    }
}

struct VideoFrameMessage {
    let sequenceNumber: UInt64
    let isKeyFrame: Bool
    let encodedSample: Data

    var encoded: Data {
        var result = Data(capacity: 9 + encodedSample.count)
        result.append(isKeyFrame ? 1 : 0)
        var sequence = sequenceNumber.bigEndian
        Swift.withUnsafeBytes(of: &sequence) { result.append(contentsOf: $0) }
        result.append(encodedSample)
        return result
    }

    init(sequenceNumber: UInt64, isKeyFrame: Bool, encodedSample: Data) {
        self.sequenceNumber = sequenceNumber
        self.isKeyFrame = isKeyFrame
        self.encodedSample = encodedSample
    }

    init?(data: Data) {
        guard data.count > 9 else { return nil }
        isKeyFrame = data[data.startIndex] != 0
        sequenceNumber = data[data.index(data.startIndex, offsetBy: 1)..<data.index(
            data.startIndex,
            offsetBy: 9
        )].reduce(UInt64(0)) { partial, byte in
            (partial << 8) | UInt64(byte)
        }
        encodedSample = Data(data.dropFirst(9))
    }
}
