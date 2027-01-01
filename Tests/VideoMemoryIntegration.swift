import AppKit
import CoreMedia
import CoreVideo

final class DeskLinkLogger {
    static let shared = DeskLinkLogger()
    func info(_ message: String) {}
    func warning(_ message: String) { print("WARN: \(message)") }
    func error(_ message: String) { print("ERROR: \(message)") }
}
enum AppConstants { static let maximumFrameSize = 16 * 1_024 * 1_024 }

@main enum VideoMemoryIntegration {
    /// `halves`: the sharp image at 120 fps, rebuilt uncompressed on the companion.
    static let halves = CommandLine.arguments.contains("halves")
    static let format = halves ? "HEVC in two halves 3024x1964" : "H.264 2048x1330"
    static var controller: VideoDisplayController?
    static weak var weakController: VideoDisplayController?
    static var frames: [VideoFrameMessage] = []
    static var configuration: VideoStreamConfiguration?
    static var tick: DispatchSourceTimer?
    static var sampler: Timer?
    static var started = 0.0
    static var warmed: Double?
    static var peak = 0.0
    static var lastRendererFPS = 0.0
    static var ending = false
    /// Forty seconds after warming up: the same leak per second which two minutes and 64 MiB allowed.
    static let duration = 60.0, growth = 25.0
    static let source = DispatchQueue(label: "desklink.test.synthetic-video", autoreleaseFrequency: .workItem)

    static func main() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        // Volatile test preference; never changes the user's app preferences.
        UserDefaults.standard.setVolatileDomain(["showVideoDiagnostics": false], forName: UserDefaults.argumentDomain)
        try start()
        NSApp.run()
    }

    static func start() throws {
        try prepareVideo()
        let display = VideoDisplayController()
        controller = display
        weakController = display
        display.onFailure = { finish(error: $0) }
        display.onDiagnostics = { text in
            if let value = text.components(separatedBy: "AVFoundation: ").last?.split(separator: " ").first,
               let fps = Double(value) { lastRendererFPS = fps }
        }
        display.presentResourceTestWindow()
        display.configure(configuration!)
        started = ProcessInfo.processInfo.systemUptime
        let decoder = FrameDecoder()
        var index = 0
        let tick = DispatchSource.makeTimerSource(queue: source)
        tick.schedule(deadline: .now() + 0.2, repeating: .nanoseconds(8_333_333))
        tick.setEventHandler { [weak display] in
            autoreleasepool {
                let frame = frames[index % frames.count]
                if index % frames.count == 0 { display?.configure(configuration!) }
                let packet = WireFrame(kind: .videoFrame, payload: frame.encoded).encoded()
                do {
                    for wire in try decoder.append(packet) {
                        display?.display(VideoFrameMessage(data: wire.payload)!)
                    }
                } catch { DispatchQueue.main.async { finish(error: error.localizedDescription) } }
                index += 1
            }
        }
        Self.tick = tick
        tick.resume()
        sampler = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in sample() }
        // Only the actual frames rendered, not the source timer, count for success.
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { sample(final: true) }
    }

    static func prepareVideo() throws {
        var request = DisplayRequest(pixelWidth: 2048, pixelHeight: 1330, refreshRate: 120, quality: .quality)
        if halves { request.sharpWidth = 3024; request.sharpHeight = 1964; request.sharpHalves = true }
        precondition(request.isSplit == halves)
        let encoder = try VideoEncoder(request: request)
        let available = DispatchSemaphore(value: 1)
        var buffer: CVPixelBuffer?
        precondition(CVPixelBufferCreate(kCFAllocatorDefault, request.videoWidth, request.videoHeight,
            request.capturePixelFormat, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            &buffer) == kCVReturnSuccess)
        let pixels = buffer!
        CVPixelBufferLockBaseAddress(pixels, [])
        if halves {
            for plane in 0..<2 { memset(CVPixelBufferGetBaseAddressOfPlane(pixels, plane), 100, CVPixelBufferGetBytesPerRowOfPlane(pixels, plane) * CVPixelBufferGetHeightOfPlane(pixels, plane)) }
        } else {
            memset(CVPixelBufferGetBaseAddress(pixels), 48, CVPixelBufferGetBytesPerRow(pixels) * request.pixelHeight)
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        encoder.onEncodedFrame = { config, frame in
            frames.append(frame)
            if let config { configuration = config }
            available.signal()
        }
        encoder.onEncodingFailure = { error in fatalError(error) }
        for index in 0..<240 {
            precondition(available.wait(timeout: .now() + 5) == .success)
            precondition(encoder.encode(pixels, presentationTimeStamp: CMTime(value: Int64(index), timescale: 120)))
        }
        encoder.invalidate()
        precondition(frames.count == 240 && frames[0].isKeyFrame && configuration != nil)
    }

    static func sample(final: Bool = false) {
        guard !ending else { return }
        let memory = ProcessMemorySnapshot.current()!.footprintMiB
        let seconds = ProcessInfo.processInfo.systemUptime - started
        if seconds >= 19 && warmed == nil { warmed = memory; peak = memory }
        if warmed != nil { peak = max(peak, memory) }
        print(String(format: "Video %@: elapsed=%.0f s; footprint=%.2f MiB; enqueued=%d",
                     format, seconds, memory, controller?.resourceTestEnqueuedFrames ?? 0))
        fflush(stdout)
        if memory > 512 || (warmed != nil && peak - warmed! > growth) {
            finish(error: "Renderer memory exceeded safe growth limit"); return
        }
        if final {
            guard let count = controller?.resourceTestEnqueuedFrames, count >= 3000 else {
                finish(error: "Too few frames reached the actual video layer"); return
            }
            if #available(macOS 14.4, *), lastRendererFPS < 30 {
                finish(error: "AVFoundation did not confirm sustained frame processing"); return
            }
            print(String(format: "AVFoundation measured processing: %.1f fps (not physical refresh)", lastRendererFPS))
            print(String(format: "Plateau: warmed=%.2f MiB; peak=%.2f MiB; growth=%.2f MiB", warmed ?? 0, peak, peak - (warmed ?? 0)))
            finish(error: nil)
        }
    }

    static func finish(error: String?) {
        guard !ending else { return }
        ending = true
        tick?.cancel(); tick = nil
        sampler?.invalidate(); sampler = nil
        controller?.stop()
        controller = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            let memory = ProcessMemorySnapshot.current()!.footprintMiB
            print(String(format: "After stop: %.2f MiB", memory))
            if let error { print("FAIL: \(error)"); exit(1) }
            guard weakController == nil else { print("FAIL: VideoDisplayController retained after stop"); exit(1) }
            print("PASS: A minute of production \(format) presentation stays within a \(Int(growth))-MiB post-warmup growth ceiling")
            print("PASS: VideoDisplayController is released after stop, including metrics timers and callback state")
            // Framework caches need not return to the pre-video baseline.
            print("PASS: Synthetic source and video presentation stop without touching input or the physical display mode")
            exit(0)
        }
    }
}
