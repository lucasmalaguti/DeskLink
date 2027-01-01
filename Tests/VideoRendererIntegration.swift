import AppKit
import AVFoundation
import CoreMedia
import CoreVideo

/// Small synthetic video window for six seconds, with NO screen/input capture.
/// Verifies that real renderer metrics are available independently of enqueue.
@available(macOS 14.4, *)
@main
enum VideoRendererIntegration {
    static let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 320, height: 200),
                                 styleMask: [.titled], backing: .buffered, defer: false)
    static let layer = AVSampleBufferDisplayLayer()
    static var buffers: [CVPixelBuffer] = []
    static var timer: Timer?
    static var queued = 0
    static var meter = VideoRendererMeter()

    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        window.title = "DeskLink: metrics test (6 s)"
        window.isReleasedWhenClosed = false
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        view.wantsLayer = true
        layer.frame = view.bounds
        view.layer?.addSublayer(layer)
        window.contentView = view
        window.orderFrontRegardless()
        for index in 0..<32 {
            var buffer: CVPixelBuffer?
            precondition(CVPixelBufferCreate(kCFAllocatorDefault, 320, 180, kCVPixelFormatType_32BGRA,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer) == kCVReturnSuccess)
            let image = buffer!
            CVPixelBufferLockBaseAddress(image, [])
            let pixels = CVPixelBufferGetBaseAddress(image)!.assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRow(image)
            for y in 0..<180 { for x in 0..<320 {
                let value: UInt8 = abs(x - index * 10) < 6 ? 150 : 30
                let offset = y * row + x * 4
                pixels[offset] = value; pixels[offset + 1] = value; pixels[offset + 2] = value; pixels[offset + 3] = 255
            } }
            CVPixelBufferUnlockBaseAddress(image, [])
            buffers.append(image)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1 / 120, repeats: true) { _ in enqueue() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { sample(final: false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { sample(final: true) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { finish(code: 2, message: "FAIL: Metrics callback timed out") }
        NSApp.run()
    }

    static func enqueue() {
        let image = buffers[queued % buffers.count]
        var format: CMVideoFormatDescription?
        precondition(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
            imageBuffer: image, formatDescriptionOut: &format) == noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 120),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        precondition(CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault,
            imageBuffer: image, formatDescription: format!, sampleTiming: &timing,
            sampleBufferOut: &sample) == noErr)
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample!, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        layer.enqueue(sample!)
        queued += 1
    }

    static func sample(final: Bool) {
        layer.sampleBufferRenderer.loadVideoPerformanceMetrics { metrics in
            DispatchQueue.main.async {
                guard let metrics else { finish(code: 1, message: "FAIL: AVFoundation returned no real metrics"); return }
                let report = meter.sample(now: ProcessInfo.processInfo.systemUptime,
                    total: metrics.totalNumberOfFrames, dropped: metrics.numberOfDroppedFrames,
                    corrupted: metrics.numberOfCorruptedFrames)
                print("Metrics: total=\(metrics.totalNumberOfFrames), dropped=\(metrics.numberOfDroppedFrames), enqueueCalls=\(queued)")
                if final {
                    guard let report, metrics.totalNumberOfFrames > 0 else {
                        finish(code: 1, message: "FAIL: No usable delta of renderer counters"); return
                    }
                    print(report)
                    finish(code: 0, message: "PASS: Real AVFoundation snapshots produce a measured rate, independent of target FPS")
                }
            }
        }
    }

    static func finish(code: Int32, message: String) {
        timer?.invalidate()
        layer.flushAndRemoveImage()
        window.orderOut(nil)
        print(message)
        exit(code)
    }
}
