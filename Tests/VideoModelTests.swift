import CoreMedia
import Foundation

func runVideoModelTests() {
    func rate(_ mode: Double, _ maxFPS: Int, _ shortest: Double, _ longest: Double) -> Double {
        DisplayRequest.preferredRefreshRate(modeRate: mode, maximumFPS: maxFPS,
            minimumInterval: shortest, maximumInterval: longest)
    }
    check(rate(0, 120, 1 / 120, 1 / 24) == 120, "ProMotion zero-Hz CG mode negotiates 120 fps")
    check(rate(60, 120, 1 / 120, 1 / 24) == 120, "ProMotion nominal 60-Hz mode uses its variable range")
    check(rate(60, 120, 1 / 60, 1 / 60) == 60, "Explicit fixed 60-Hz mode is respected")
    check(rate(60, 60, 1 / 60, 1 / 60) == 60, "MacBook Air 60-Hz panel remains 60 fps")
    check(rate(0, 60, 1 / 60, 1 / 60) == 60, "Unknown CG rate on fixed panel uses AppKit 60 Hz")
    check(rate(0, 0, 1 / 120, 1 / 24) == 120, "Refresh interval is a fallback when maximum FPS is absent")
    check(rate(0, 0, 0, 0) == 60, "Missing capabilities retain safe 60-fps fallback")
    check(rate(.nan, 0, .nan, .infinity) == 60, "Invalid display timing cannot escape onto the wire")
    check(rate(.infinity, 0, 0, 0) == 60, "Infinite mode rate uses fallback")
    check(rate(240, 240, 1 / 240, 1 / 240) == 120, "Rates above supported protocol ceiling are capped at 120")
    check(rate(59.94, 60, 1 / 59.94, 1 / 59.94) == 59.94, "Fractional fixed refresh rate is not rounded")
    check(rate(48, 120, 1 / 48, 1 / 48) == 48, "Fixed 48-Hz editing mode is preserved")

    let pro = DisplayRequest(pixelWidth: 3024, pixelHeight: 1964, refreshRate: 120, quality: .quality)
    let air = DisplayRequest(pixelWidth: 2048, pixelHeight: 1280, refreshRate: 60, quality: .balanced)
    let fractional = DisplayRequest(pixelWidth: 1920, pixelHeight: 1080, refreshRate: 59.94, quality: .balanced)
    check(abs(CMTimeGetSeconds(pro.captureFrameInterval) - 0.9 / 120.0) < 0.000001,
          "At 120 fps the capture interval is just below 8.33 ms, so that jitter does not skip an update")
    check(abs(CMTimeGetSeconds(air.captureFrameInterval) - 0.9 / 60.0) < 0.000001,
          "A 60-Hz MacBook Air keeps its own rate")
    check(abs(CMTimeGetSeconds(fractional.captureFrameInterval) - 0.9 / 59.94) < 0.000002,
          "Fractional capture timing is preserved")
    check(pro.keyFrameInterval(onRequest: false) == 240 && air.keyFrameInterval(onRequest: false) == 120
          && pro.keyFrameInterval(onRequest: true) == 240,
          "Keyframe cadence remains two seconds at both rates on a cable")
    check(pro.matchesMode(width: 3024, height: 1964, refreshRate: 120), "Requested Pro mode matches exactly")
    check(!pro.matchesMode(width: 3024, height: 1964, refreshRate: 60), "A 60-Hz mode cannot silently satisfy a 120-Hz request")
    check(!pro.matchesMode(width: 3024, height: 1964, refreshRate: 0), "Unknown virtual mode rate is not claimed as 120 Hz")
    check(!pro.matchesMode(width: 3024, height: 1964, refreshRate: .nan), "NaN virtual rate is rejected")
    check(!pro.matchesMode(width: 2048, height: 1280, refreshRate: 120), "Refresh match cannot change requested resolution")
    check(fractional.matchesMode(width: 1920, height: 1080, refreshRate: 60), "Nominal fractional refresh tolerates mode rounding")
    check((try? JSONDecoder().decode(DisplayRequest.self, from: JSONEncoder().encode(pro))) == pro,
          "120-Hz request survives existing JSON protocol unchanged")
    check((try? JSONDecoder().decode(DisplayRequest.self, from: JSONEncoder().encode(air))) == air,
          "Legacy 60-Hz request survives existing JSON protocol unchanged")
    for profile in VideoQualityProfile.allCases where !profile.isForWiFi {
        let previous = profile.bitRate(forPixelWidth: 3024, height: 1964)
        check(profile.bitRate(forPixelWidth: 3024, height: 1964, refreshRate: 60) == previous,
              "\(profile.rawValue) retains previous 60-fps bitrate")
        check(profile.bitRate(forPixelWidth: 3024, height: 1964, refreshRate: 120) == previous * 2,
              "\(profile.rawValue) preserves quality per frame at 120 fps")
        check(!profile.detail.contains("60 fps"), "\(profile.rawValue) no longer advertises a fixed 60-fps limit")
    }
    func panel(_ quality: VideoQualityProfile, _ width: Int = 2048, _ height: Int = 1330, _ rate: Double = 120) -> DisplayRequest {
        DisplayRequest(pixelWidth: width, pixelHeight: height, refreshRate: rate, quality: quality)
    }
    let wifi = panel(.wifi), light = panel(.wifiLight), minimum = panel(.wifiMinimum)
    check([wifi, light, minimum].allSatisfy { $0.quality.isForWiFi && $0.matchesMode(width: 2048, height: 1330, refreshRate: 120) },
          "Wi-Fi profiles keep the monitor's size and rate, so windows are never rearranged")
    check(wifi.videoWidth == 2048 && wifi.videoHeight == 1330 && wifi.videoRefreshRate == 60, "Wi-Fi sends the whole image at up to 60 fps")
    check(light.videoWidth == 1536 && light.videoHeight == 998 && light.videoRefreshRate == 60, "Weak Wi-Fi sends 75% of the size")
    check(minimum.videoWidth == 1024 && minimum.videoHeight == 666 && minimum.videoRefreshRate == 30, "Very weak Wi-Fi sends half the size at 30 fps")
    let odd = panel(.wifiLight, 1511, 983, 59.94)
    check(odd.videoWidth % 2 == 0 && odd.videoHeight % 2 == 0 && odd.videoRefreshRate == 59.94,
          "Reduced images have even sizes and never exceed the panel's own rate")
    check(pro.videoWidth == 3024 && pro.videoHeight == 1964 && pro.videoRefreshRate == 120 && pro.videoSummary == pro.summary,
          "Cable profiles still send the unmodified image")
    check(light.videoSummary.contains("1536 × 998 at 60 fps") && light.videoSummary.hasPrefix(light.summary),
          "A reduced image is stated next to the monitor's size")
    func sent(_ request: DisplayRequest) -> Int {
        request.quality.bitRate(forPixelWidth: request.videoWidth, height: request.videoHeight, refreshRate: request.videoRefreshRate)
    }
    check(sent(panel(.responsive)) > 20_000_000 && (5_000_000...6_000_000).contains(sent(wifi))
          && (2_800_000...3_200_000).contains(sent(light)) && (1_300_000...1_600_000).contains(sent(minimum)),
          "Each Wi-Fi profile needs clearly less bandwidth than the previous one")
    check(sent(panel(.wifi, 3840, 2400)) == 8_000_000 && sent(panel(.wifiLight, 3840, 2400)) == 4_000_000
          && sent(panel(.wifiMinimum, 3840, 2400)) == 2_000_000, "A larger panel cannot raise a Wi-Fi profile above its ceiling")
    check(wifi.keyFrameInterval(onRequest: true) == 1800 && wifi.keyFrameInterval(onRequest: false) == 120,
          "Wi-Fi sends complete frames on request, or every two seconds to an older companion")
    check(abs(CMTimeGetSeconds(minimum.captureFrameInterval) - 0.9 / 30) < 0.000001
          && abs(CMTimeGetSeconds(wifi.captureFrameInterval) - 0.9 / 60) < 0.000001,
          "Sending some of the updates tolerates jitter: 15 ms selects every second one of 8.33 ms, never each one")

    func sharp(_ quality: VideoQualityProfile = .quality, _ width: Int = 3024, _ height: Int = 1964, desktop: (Int, Int) = (2048, 1330)) -> DisplayRequest {
        DisplayRequest(pixelWidth: desktop.0, pixelHeight: desktop.1, refreshRate: 120, quality: quality, sharpWidth: width, sharpHeight: height)
    }
    let detailed = sharp()
    check(detailed.isSharp && detailed.videoWidth == 3024 && detailed.videoHeight == 1964 && detailed.videoRefreshRate == 60,
          "A sharp image has the panel's pixels, at a rate the encoder sustains")
    check(detailed.capturePixelFormat == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange && pro.capturePixelFormat == kCVPixelFormatType_32BGRA,
          "Only a sharp image is captured in the encoder's own format")
    check(detailed.matchesMode(width: 2048, height: 1330, pixelWidth: 4096, pixelHeight: 2660, refreshRate: 120)
          && !detailed.matchesMode(width: 2048, height: 1330, pixelWidth: 2048, pixelHeight: 1330, refreshRate: 120)
          && !detailed.matchesMode(width: 4096, height: 2660, pixelWidth: 4096, pixelHeight: 2660, refreshRate: 120),
          "The sharp monitor has the same size with twice the pixels; no look-alike is accepted")
    check(panel(.quality).matchesMode(width: 2048, height: 1330, pixelWidth: 2048, pixelHeight: 1330, refreshRate: 120)
          && !panel(.quality).matchesMode(width: 2048, height: 1330, pixelWidth: 4096, pixelHeight: 2660, refreshRate: 120),
          "The ordinary monitor keeps one pixel per point")
    check(VideoQualityProfile.allCases.filter(\.isForWiFi).allSatisfy { !sharp($0).isSharp && sharp($0).videoWidth <= 2048 },
          "Wi-Fi profiles never send the larger image")
    check([sharp(.quality, 2048, 1330), sharp(.quality, 4098, 2662), sharp(.quality, 3023, 1964), sharp(.quality, 0, 0), sharp(.quality, -4, 1964),
           sharp(.quality, 5000, 3000, desktop: (4100, 2600))].allSatisfy { !$0.isSharp && $0.videoWidth == $0.pixelWidth },
          "Sizes which cannot be sharp fall back to the ordinary image")
    var halves = detailed
    halves.sharpHalves = true
    check(halves.isSplit && halves.videoRefreshRate == 120 && halves.videoWidth == 3024, "A companion which joins two halves receives a sharp image at 120 fps")
    check(!detailed.isSplit && halves.withoutHalves == detailed, "An older companion keeps the whole image at 60 fps")
    check(halves.withoutSharpness == panel(.quality), "Without a sharp monitor no halves are left either")
    var slow = DisplayRequest(pixelWidth: 2048, pixelHeight: 1330, refreshRate: 60, quality: .quality, sharpWidth: 3024, sharpHeight: 1964, sharpHalves: true)
    check(!slow.isSplit && slow.videoRefreshRate == 60, "One encoder is enough for a 60-Hz panel")
    slow.sharpWidth = nil
    check(!slow.isSplit, "Halves alone never make an ordinary image sharp")
    check([1964, 1890, 2234, 1200, 64].allSatisfy { let top = VideoHalves.topHeight(of: $0); return top % 32 == 0 && top > 0 && top < $0 && ($0 - top) % 2 == 0 && abs(2 * top - $0) <= 32 },
          "The join falls on a coding block, near the middle, for every panel")
    let packed = VideoHalves.pack(Data([1, 2, 3]), Data([4, 5]))
    check(VideoHalves.unpack(packed).map { $0.top == Data([1, 2, 3]) && $0.bottom == Data([4, 5]) } == true
          && VideoHalves.unpack(Data([9]) + packed).map { $0.top == Data([1, 2, 3]) } != true
          && VideoHalves.unpack((Data([9, 9]) + packed).dropFirst(2)).map { $0.bottom == Data([4, 5]) } == true, "Both halves survive the protocol")
    check([Data(), Data([0, 0, 0, 1]), Data([0, 0, 0, 0, 7]), Data([0, 0, 0, 1, 7]), Data([255, 255, 255, 255, 7, 7])].allSatisfy { VideoHalves.unpack($0) == nil },
          "A message without both halves is refused")

    func part(_ value: UInt8, key: Bool = false) -> VideoPartAssembler.Part { .image(Data([value]), isKeyFrame: key, parameterSets: key ? [Data([value])] : nil) }
    func text(_ whole: VideoPartAssembler.Whole?) -> String {
        switch whole {
        case nil: return "-"
        case .failure: return "lost"
        case .image(let data, let key, let sets): return data.map { "\($0[0])" }.joined(separator: "+") + (key ? " key \(sets.count)" : "")
        }
    }
    var parts = VideoPartAssembler(parts: 2)
    for index in 1...7 { parts.begin(index) }
    check(text(parts.finish(1, part: 1, part(11, key: true))) == "-" && text(parts.finish(2, part: 1, part(12))) == "-"
          && text(parts.finish(1, part: 0, part(1, key: true))) == "1+11 key 2" && text(parts.finish(2, part: 0, part(2))) == "2+12",
          "Only halves of the same image are put together, upper one first")
    check(text(parts.finish(3, part: 0, .failure("x"))) == "-" && !parts.needsKeyFrame && text(parts.finish(3, part: 1, part(13))) == "lost" && parts.needsKeyFrame,
          "An image without one half is reported once and asks for a complete one")
    _ = parts.finish(4, part: 0, part(4))
    check(text(parts.finish(4, part: 1, part(14))) == "lost", "Images which refer to the lost one are not sent")
    _ = parts.finish(5, part: 0, part(5, key: true))
    check(text(parts.finish(5, part: 1, part(15))) == "lost" && parts.needsKeyFrame, "One complete half is not enough to continue")
    _ = parts.finish(6, part: 0, part(6, key: true))
    check(text(parts.finish(6, part: 1, part(16, key: true))) == "6+16 key 2" && !parts.needsKeyFrame, "A complete image resumes the video")
    check(text(parts.finish(6, part: 1, part(16))) == "-" && text(parts.finish(99, part: 0, part(1))) == "-", "Late or unknown outcomes are ignored")
    var late = VideoPartAssembler(parts: 2)
    late.begin(1); late.begin(2)
    _ = late.finish(2, part: 0, .failure("x")); _ = late.finish(1, part: 0, part(1, key: true)); _ = late.finish(2, part: 1, part(12))
    check(text(late.finish(1, part: 1, part(11, key: true))) == "lost" && late.needsKeyFrame, "A complete image older than the loss cannot end the wait")
    var single = VideoPartAssembler(parts: 1)
    single.begin(1); single.begin(2)
    check(text(single.finish(1, part: 0, .failure("x"))) == "lost" && !single.needsKeyFrame && text(single.finish(2, part: 0, part(2))) == "2",
          "With one encoder a dropped image is not a reference: the video simply continues")
    check(detailed.withoutSharpness == panel(.quality), "The fallback is exactly the ordinary request")
    check((try? JSONDecoder().decode(DisplayRequest.self, from: JSONEncoder().encode(detailed))) == detailed, "The sharp request survives the protocol")
    check(String(data: (try? JSONEncoder().encode(panel(.quality))) ?? Data(), encoding: .utf8)?.contains("sharp") == false,
          "Without the option nothing new is sent")

    var flow = VideoFlow(confirmsDelivery: true, refreshRate: 60)
    check(flow.limit == 2 && VideoFlow(confirmsDelivery: true, refreshRate: 120).limit == 3
          && VideoFlow(confirmsDelivery: true, refreshRate: 30).limit == 1, "The queue holds about 25 ms of images at any rate")
    for time in [10.0, 10.1] { check(!flow.isFull, "There is room for a new frame"); flow.begin(); flow.depart(now: time); flow.finish() }
    check(flow.isFull, "Frames accepted by the local network still count until the companion receives them")
    check(abs((flow.deliver(now: 10.25) ?? 0) - 0.25) < 0.0001 && !flow.isFull, "A receipt frees one place and measures the oldest frame")
    _ = flow.deliver(now: 11)
    check(flow.deliver(now: 12) == nil && !flow.isFull, "Receipts of a previous stream are ignored")
    flow.begin(); flow.begin()
    check(flow.isFull, "Two frames being encoded are still the limit")
    flow.finish(); flow.finish(); flow.finish()
    check(!flow.isFull, "Abandoned frames leave no debt")
    var unconfirmed = VideoFlow(confirmsDelivery: false, refreshRate: 60)
    for _ in 0..<50 { unconfirmed.begin(); unconfirmed.depart(now: 1); unconfirmed.finish() }
    check(!unconfirmed.isFull, "An older companion, which confirms nothing, never stalls the video")

    var deliveries = VideoCadenceMeter()
    _ = deliveries.reportIfDue(now: 0)
    deliveries.recordDelivery(0.010); deliveries.recordDelivery(0.110)
    check(deliveries.reportIfDue(now: 10)?.contains("delivery=60 ms (worst 110 ms)") == true, "Network delay is reported, average and worst")
    check(deliveries.reportIfDue(now: 20)?.contains("delivery") == false, "No delivery measurement is invented without receipts")
    let oldHello = Data(#"{"protocolVersion":6,"deviceName":"MBP","pairingCode":"","displayRequest":{"pixelWidth":2048,"pixelHeight":1330,"refreshRate":120,"quality":"quality"}}"#.utf8)
    check((try? JSONDecoder().decode(HelloMessage.self, from: oldHello)).map { $0.videoReceipts == nil } == true,
          "A companion with an older version still connects, without receipts")

    var meter = VideoCadenceMeter()
    check(meter.reportIfDue(now: 100) == nil, "Cadence diagnostics initialize without an artificial FPS sample")
    for _ in 0..<1200 { meter.recordCapture(skipped: false); meter.recordEncoded(); meter.recordSent() }
    check(meter.reportIfDue(now: 109) == nil, "Cadence diagnostics are bounded to ten-second intervals")
    let report = meter.reportIfDue(now: 110) ?? ""
    check(report.contains("captured=120.0") && report.contains("sent=120.0"), "Cadence reports measured throughput, not target rate")
    check(meter.reportIfDue(now: 120)?.contains("sent=0.0") == true, "Cadence window resets after each report")
    var renderer = VideoRendererMeter()
    check(renderer.sample(now: 0, total: 0, dropped: 0, corrupted: 0) == nil, "Renderer measurement needs two real snapshots")
    check(renderer.sample(now: 2, total: 240, dropped: 120, corrupted: 0)?.contains("60.0 fps") == true,
          "240 submitted frames with 120 drops over two seconds reports 60, not 120 fps")
    check(renderer.sample(now: 4, total: 480, dropped: 120, corrupted: 0)?.contains("120.0 fps") == true,
          "Renderer reports 120 only when its counters support 120 frames/sec")
    check(renderer.sample(now: 6, total: 480, dropped: 120, corrupted: 0)?.contains("0.0 fps") == true,
          "A static renderer reports zero new frames, not the configured refresh rate")
    check(renderer.sample(now: 8, total: 10, dropped: 0, corrupted: 0) == nil,
          "A flush/counter reset cannot create negative or inflated FPS")
    check(renderer.sample(now: 10, total: 130, dropped: 0, corrupted: 2)?.contains("corrupted: 2") == true,
          "Corrupted renderer frames are exposed separately")
    check(renderer.sample(now: 10, total: 130, dropped: 0, corrupted: 2) == nil,
          "Zero-duration metric samples are rejected")
    check(renderer.sample(now: 12, total: 1, dropped: 2, corrupted: 0) == nil,
          "Inconsistent AVFoundation counters cannot be labeled as measured FPS")
    let oldConfiguration = Data(#"{"codec":"h264-avcc","pixelWidth":2048,"pixelHeight":1280,"parameterSets":[]}"#.utf8)
    check((try? JSONDecoder().decode(VideoStreamConfiguration.self, from: oldConfiguration))?.refreshRate == nil,
          "Older peers without target metadata remain decodable, without inventing a target rate")
}
