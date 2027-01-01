import AppKit
import CoreMedia
import CoreVideo
import VideoToolbox

/// The main Mac's two encoders and the companion's two decoders, on synthetic scrolling text.
enum VideoHalvesIntegration {
    static let request = DisplayRequest(pixelWidth: 2048, pixelHeight: 1330, refreshRate: 120, quality: .quality,
                                        sharpWidth: 3024, sharpHeight: 1964, sharpHalves: true)
    static let width = 3024, height = 1964, seam = VideoHalves.topHeight(of: 1964), step = 6
    static func check(_ value: Bool, _ label: String) { VideoEncoderIntegration.check(value, label) }

    /// Text over the whole image, moved up by `step` lines in each frame.
    static func scrollingText(_ count: Int) -> [CVPixelBuffer] {
        let tall = height + count * step
        let context = CGContext(data: nil, width: width, height: tall, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSColor(white: 0.12, alpha: 1).setFill(); NSRect(x: 0, y: 0, width: width, height: tall).fill()
        for line in 0..<(tall / 24 + 1) {
            let text = String(repeating: "linha \(line) let valor = calcular(\(line * 7919 % 997)); ", count: 8) as NSString
            text.draw(at: NSPoint(x: 20, y: line * 24), withAttributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 18, weight: .regular), .foregroundColor: NSColor(white: 0.85, alpha: 1)])
        }
        NSGraphicsContext.current = nil
        return (0..<count).map { index in
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            CVPixelBufferLockBaseAddress(buffer!, [])
            for y in 0..<height {
                memcpy(CVPixelBufferGetBaseAddress(buffer!)! + y * CVPixelBufferGetBytesPerRow(buffer!), context.data! + (y + index * step) * width * 4, width * 4)
            }
            CVPixelBufferUnlockBaseAddress(buffer!, [])
            return VideoEncoderIntegration.converted(buffer!, to: request.capturePixelFormat)
        }
    }

    /// Mean difference of brightness between two images, in some lines.
    static func difference(_ a: CVPixelBuffer, _ b: CVPixelBuffer, _ lines: Range<Int>, shift: Int = 0) -> Double {
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        func line(_ image: CVPixelBuffer, _ y: Int) -> UnsafePointer<UInt8> {
            UnsafePointer((CVPixelBufferGetBaseAddressOfPlane(image, 0)! + y * CVPixelBufferGetBytesPerRowOfPlane(image, 0)).assumingMemoryBound(to: UInt8.self))
        }
        var total = 0
        for y in lines { let p = line(a, y), q = line(b, y + shift); for x in 0..<width { total += abs(Int(p[x]) - Int(q[x])) } }
        return Double(total) / Double(lines.count * width)
    }

    static func encode(_ images: [CVPixelBuffer], count: Int, fps: Double) throws -> (VideoStreamConfiguration, [VideoFrameMessage]) {
        let encoder = try VideoEncoder(request: request, keyFramesOnRequest: true)
        let lock = NSLock(), room = DispatchSemaphore(value: 2)
        var frames: [VideoFrameMessage] = [], configuration: VideoStreamConfiguration?
        encoder.onEncodedFrame = { value, frame in
            lock.lock(); frames.append(frame); if let value { configuration = value }; lock.unlock(); room.signal()
        }
        encoder.onEncodingFailure = { fatalError($0) }
        for index in 0..<count {
            precondition(room.wait(timeout: .now() + 5) == .success, "Encoder stalled")
            let time = CMTime(seconds: Double(index) / fps, preferredTimescale: 600_000)
            precondition(encoder.encode(images[index % images.count], presentationTimeStamp: time), "Encode call failed")
        }
        encoder.invalidate()
        lock.lock(); defer { lock.unlock() }
        return (configuration!, frames)
    }

    static func run() throws {
        let images = scrollingText(40)
        let (configuration, frames) = try encode(images, count: 40, fps: 120)
        check(frames.count == 40 && configuration.topHeight == seam && configuration.pixelHeight == height
              && configuration.parameterSets != configuration.bottomParameterSets, "Halves: each image crosses the network as one message")
        let sent = try JSONEncoder().encode(configuration)
        let received = try JSONDecoder().decode(VideoStreamConfiguration.self, from: sent)
        guard let joiner = VideoJoiner(received) else { fatalError("No decoder for the halves") }
        let start = ProcessInfo.processInfo.systemUptime
        let joined = frames.map { joiner.join($0.encodedSample, isKeyFrame: $0.isKeyFrame) }
        let each = (ProcessInfo.processInfo.systemUptime - start) / Double(frames.count) * 1000
        check(joined.allSatisfy { $0 != nil }, String(format: "Halves: every image is rebuilt (%.1f ms each on this Mac)", each))

        let results = joined.compactMap { $0 }, around = (seam - 8)..<(seam + 8)
        let above = 0..<seam, below = seam..<height
        check(results.enumerated().allSatisfy { index, image in
            [above, below].allSatisfy { part in
                let own = difference(image, images[index], part)
                return [index - 1, index + 1].filter(images.indices.contains).allSatisfy { own * 2 < difference(image, images[$0], part) }
            }
        }, "Halves: both always show the same moment, in all 40 images")
        let edge = zip(results, images).map { difference($0, $1, around) }.reduce(0, +) / 40
        let inside = zip(results, images).map { (difference($0, $1, 480..<496) + difference($0, $1, 1472..<1488)) / 2 }.reduce(0, +) / 40
        check(edge < inside * 1.5 + 0.5, String(format: "Halves: the join is as exact as the rest of the image (%.2f and %.2f of 255)", edge, inside))

        let flat = VideoEncoderIntegration.converted({
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            VideoEncoderIntegration.paint(buffer!); return buffer!
        }(), to: request.capturePixelFormat)
        let (plain, plainFrames) = try encode([flat], count: 6, fps: 2)
        let still = VideoJoiner(plain)!, last = plainFrames.compactMap { still.join($0.encodedSample, isKeyFrame: $0.isKeyFrame) }
        check(last.count == 6 && difference(last[5], last[5], (seam - 8)..<seam, shift: 8) < 0.6, "Halves: a flat area shows no line at the join")
        let slow = try encode(images, count: 14, fps: 2), slowJoiner = VideoJoiner(slow.0)!
        check(slow.1.allSatisfy { slowJoiner.join($0.encodedSample, isKeyFrame: $0.isKeyFrame) != nil }, "Halves: an almost still desktop continues for seconds")

        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: results[0], formatDescriptionOut: &format)
        let shown = CMVideoFormatDescriptionGetPresentationDimensions(format!, usePixelAspectRatio: true, useCleanAperture: true)
        check(shown == CGSize(width: width, height: height), "Halves: macOS shows the whole image, not the size of one half \(shown)")
        let matrix = CVBufferCopyAttachment(results[0], kCVImageBufferYCbCrMatrixKey, nil) as? String
        check(matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String, "Halves: the colors keep their description")

        let good = VideoHalves.unpack(frames[0].encodedSample)!
        let damaged = VideoHalves.pack(good.top, Data(repeating: 0xEE, count: good.bottom.count))
        check(VideoJoiner(received)!.join(damaged, isKeyFrame: true) == nil && VideoJoiner(received)!.join(good.top, isKeyFrame: true) == nil,
              "Halves: half an image is never shown")
        var incomplete = received; incomplete.bottomParameterSets = nil
        var impossible = received; impossible.topHeight = 1964
        check(VideoJoiner(incomplete) == nil && VideoJoiner(impossible) == nil, "Halves: an incomplete description is refused")
        controller(received, frames, damaged)
    }

    /// The production receiver, in the small test window: nothing is dedicated or captured.
    static func controller(_ configuration: VideoStreamConfiguration, _ frames: [VideoFrameMessage], _ damaged: Data) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let display = VideoDisplayController(), lock = NSLock()
        var requests = 0, receipts = 0, failures = 0, expected = 0
        display.onNeedsKeyFrame = { lock.lock(); requests += 1; lock.unlock() }
        display.onFailure = { _ in failures += 1 }
        func show(_ values: ArraySlice<VideoFrameMessage>) -> Int {
            let before = display.resourceTestEnqueuedFrames
            for value in values { expected += 1; display.display(value) { lock.lock(); receipts += 1; lock.unlock() } }
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            return display.resourceTestEnqueuedFrames - before
        }
        func asked() -> Int { lock.lock(); defer { lock.unlock() }; return requests }
        let bad = VideoFrameMessage(sequenceNumber: 1, isKeyFrame: false, encodedSample: damaged)
        let badKey = VideoFrameMessage(sequenceNumber: 1, isKeyFrame: true, encodedSample: damaged)
        display.presentResourceTestWindow()
        display.configure(configuration)
        check(show(frames[0..<10]) == 10 && asked() == 0, "Halves: the companion's receiver shows every image")
        check(show([bad]) == 0 && show(frames[10..<12]) == 0 && asked() == 1 && failures == 0, "Halves: a damaged image is skipped and a complete one requested")
        check(show(frames[0..<5]) == 5 && failures == 0, "Halves: the complete image resumes the video")
        display.setSleeping(true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        check(show(frames[0..<10]) == 0 && show(frames[1..<3]) == 0 && asked() == 1, "Halves: while the image is hidden nothing is decoded or requested")
        display.setSleeping(false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        check(show(frames[10..<12]) == 0 && asked() == 2 && show(frames[0..<5]) == 5, "Halves: showing it again requests a complete image and continues")
        check(show([badKey, badKey, badKey]) == 0 && failures == 0 && show([badKey]) == 0 && failures == 1, "Halves: a decoder which keeps failing is reported, not repeated forever")
        lock.lock()
        check(receipts == expected, "Halves: every image is confirmed to the main Mac, shown or not (\(receipts))")
        lock.unlock()
        display.stop()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }
}
