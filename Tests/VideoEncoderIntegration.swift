import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Encodes synthetic frames; never captures a screen or reads user input.
/// Throughput here is not a measurement of ProMotion presentation on the client.
@main
enum VideoEncoderIntegration {
    static var checks = 0
    static let colors = [[255, 0, 0], [0, 255, 0], [0, 0, 255], [128, 128, 128], [255, 153, 26], [26, 26, 31]]

    /// Vertical bands of known colors.
    static func paint(_ buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!, row = CVPixelBufferGetBytesPerRow(buffer)
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        var line = [UInt32](repeating: 0, count: width)
        for x in 0..<width {
            let color = colors[x * colors.count / width]
            line[x] = 0xFF00_0000 | UInt32(color[0]) << 16 | UInt32(color[1]) << 8 | UInt32(color[2])
        }
        for y in 0..<height { memcpy(base + y * row, line, width * 4) }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        // What ScreenCaptureKit declares for an ordinary display.
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
    }

    static func converted(_ buffer: CVPixelBuffer, to format: OSType) -> CVPixelBuffer {
        var output: CVPixelBuffer?, session: VTPixelTransferSession?
        CVPixelBufferCreate(kCFAllocatorDefault, CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), format,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &output)
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
        VTSessionSetProperty(session!, key: kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        precondition(VTPixelTransferSessionTransferImage(session!, from: buffer, to: output!) == noErr, "Synthetic conversion failed")
        return output!
    }

    /// Only what crosses the network: parameter sets and one complete frame.
    static func decodedColors(_ configuration: VideoStreamConfiguration, _ sample: Data) -> [[Int]] {
        if configuration.topHeight != nil {
            return VideoJoiner(configuration)?.join(sample, isKeyFrame: true).map { readColors(converted($0, to: kCVPixelFormatType_32BGRA)) } ?? []
        }
        guard let format = VideoDisplayController.makeFormatDescription(codec: configuration.codec, parameterSets: configuration.parameterSets) else { return [] }
        var session: VTDecompressionSession?, block: CMBlockBuffer?, buffer: CMSampleBuffer?, size = sample.count
        VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &session)
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: size, flags: 0, blockBufferOut: &block)
        _ = sample.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: size) }
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &buffer)
        var result: [[Int]] = []
        guard let session, let buffer else { return [] }
        VTDecompressionSessionDecodeFrame(session, sampleBuffer: buffer, flags: [], infoFlagsOut: nil) { _, _, image, _, _ in
            if let image { result = readColors(image) }
        }
        return result
    }

    static func readColors(_ image: CVPixelBuffer) -> [[Int]] {
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let base = CVPixelBufferGetBaseAddress(image)!.assumingMemoryBound(to: UInt8.self)
        let width = CVPixelBufferGetWidth(image), y = CVPixelBufferGetHeight(image) / 2
        return colors.indices.map { index in
            let pixel = base + y * CVPixelBufferGetBytesPerRow(image) + (width * (2 * index + 1) / (2 * colors.count)) * 4
            return [Int(pixel[2]), Int(pixel[1]), Int(pixel[0])]
        }
    }

    static func check(_ value: Bool, _ label: String) {
        precondition(value, "FAIL: \(label)")
        checks += 1
        print("PASS: \(label)")
    }

    static func main() throws {
        let requests = [
            DisplayRequest(pixelWidth: 2048, pixelHeight: 1280, refreshRate: 60, quality: .balanced),
            DisplayRequest(pixelWidth: 2048, pixelHeight: 1330, refreshRate: 120, quality: .quality),
            DisplayRequest(pixelWidth: 3024, pixelHeight: 1964, refreshRate: 120, quality: .quality),
            DisplayRequest(pixelWidth: 2048, pixelHeight: 1330, refreshRate: 120, quality: .wifi),
            DisplayRequest(pixelWidth: 2048, pixelHeight: 1330, refreshRate: 120, quality: .wifiLight),
            DisplayRequest(pixelWidth: 2048, pixelHeight: 1330, refreshRate: 120, quality: .wifiMinimum),
            DisplayRequest(pixelWidth: 2048, pixelHeight: 1330, refreshRate: 120, quality: .quality, sharpWidth: 3024, sharpHeight: 1964),
            VideoHalvesIntegration.request
        ]
        // Independent parts, which the script runs at the same time.
        let part = CommandLine.arguments.last.flatMap(Int.init)
        for (index, request) in requests.enumerated() where part == index % 3 {
            let encoder = try VideoEncoder(request: request, keyFramesOnRequest: true)
            var keyFrames: [UInt64] = []
            let lock = NSLock()
            let available = DispatchSemaphore(value: 2)
            var received = 0
            var errors: [String] = []
            var validConfiguration = false
            var validSequence = true
            var stream: (VideoStreamConfiguration, Data)?
            encoder.onEncodedFrame = { configuration, frame in
                lock.lock()
                received += 1
                if frame.isKeyFrame { keyFrames.append(frame.sequenceNumber) }
                validSequence = validSequence && frame.sequenceNumber == UInt64(received)
                    && !frame.encodedSample.isEmpty
                if let configuration {
                    stream = (configuration, frame.encodedSample)
                    validConfiguration = configuration.codec == (request.isSharp ? "hevc-hvcc" : "h264-avcc")
                        && configuration.pixelWidth == request.videoWidth
                        && configuration.pixelHeight == request.videoHeight
                        && configuration.refreshRate == request.videoRefreshRate
                        && configuration.parameterSets.count >= (request.isSharp ? 3 : 2)
                }
                lock.unlock()
                available.signal()
            }
            encoder.onEncodingFailure = { message in
                lock.lock(); errors.append(message); lock.unlock()
                available.signal()
            }
            var buffer: CVPixelBuffer?
            let result = CVPixelBufferCreate(kCFAllocatorDefault, request.videoWidth, request.videoHeight,
                kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            guard result == kCVReturnSuccess, let buffer else { fatalError("Synthetic pixel buffer unavailable") }
            paint(buffer)
            var source = buffer
            if request.capturePixelFormat != kCVPixelFormatType_32BGRA { source = converted(buffer, to: request.capturePixelFormat) }
            let count = 240
            let started = ProcessInfo.processInfo.systemUptime
            for index in 0..<count {
                guard available.wait(timeout: .now() + 5) == .success else { fatalError("Encoder stalled") }
                if !encoder.encode(source, presentationTimeStamp: CMTime(value: Int64(index),
                                    timescale: CMTimeScale(request.videoRefreshRate)), forceKeyFrame: index == 100) {
                    fatalError("Encode call failed")
                }
            }
            encoder.invalidate() // Drains callbacks before assertions.
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            lock.lock()
            check(errors.isEmpty, "\(request.summary): no encoder errors \(errors)")
            check(received == count && validSequence, "\(request.summary): all 240 frames returned in sequence")
            check(validConfiguration, "\(request.summary): valid \(request.isSharp ? "HEVC" : "H.264") parameter sets and the expected pixel dimensions")
            check(keyFrames.first == 1 && keyFrames.contains(101), "\(request.summary): a complete frame can be requested at any time")
            check(!request.quality.isForWiFi || keyFrames == [1, 101], "\(request.summary): Wi-Fi sends no other complete frames \(keyFrames)")
            check(encoder.usesHardwareAcceleration, "\(request.summary): VideoToolbox selected hardware acceleration")
            let seen = stream.map(decodedColors) ?? []
            check(seen.count == colors.count && zip(seen, colors).allSatisfy { got, want in zip(got, want).allSatisfy { abs($0 - $1) <= 4 } },
                  "\(request.summary): the companion rebuilds the image with the same colors \(seen)")
            lock.unlock()
            print(String(format: "Synthetic throughput: %.1f fps (not screen/network/client FPS)", Double(count) / elapsed))
        }
        if CommandLine.arguments.last == "halves" { try VideoHalvesIntegration.run() }
        guard checks > 0 else { fatalError("Unknown part") }
        print("PASS: \(checks) video encoder checks; no screen capture or input injection")
    }
}
