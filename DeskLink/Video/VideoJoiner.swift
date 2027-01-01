import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Decodes both halves and returns one image. Used from a single queue.
final class VideoJoiner {
    private let sessions: [VTDecompressionSession]
    private let formats: [CMVideoFormatDescription]
    private let heights: [Int]
    private let width: Int
    private let pool: CVPixelBufferPool

    init?(_ configuration: VideoStreamConfiguration) {
        guard let top = configuration.topHeight, let bottomSets = configuration.bottomParameterSets,
              top > 0, top % 2 == 0, top < configuration.pixelHeight, configuration.pixelHeight % 2 == 0,
              let topFormat = VideoDisplayController.makeFormatDescription(codec: configuration.codec, parameterSets: configuration.parameterSets),
              let bottomFormat = VideoDisplayController.makeFormatDescription(codec: configuration.codec, parameterSets: bottomSets),
              let pool = VideoHalves.makePool(width: configuration.pixelWidth, height: configuration.pixelHeight) else { return nil }
        let attributes = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ] as [CFString: Any] as CFDictionary
        var sessions: [VTDecompressionSession] = []
        for format in [topFormat, bottomFormat] {
            var session: VTDecompressionSession?
            guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
                decoderSpecification: nil, imageBufferAttributes: attributes, outputCallback: nil,
                decompressionSessionOut: &session) == noErr, let session else {
                sessions.forEach(VTDecompressionSessionInvalidate)
                return nil
            }
            VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            sessions.append(session)
        }
        self.sessions = sessions
        self.pool = pool
        formats = [topFormat, bottomFormat]
        heights = [top, configuration.pixelHeight - top]
        width = configuration.pixelWidth
    }

    deinit { sessions.forEach(VTDecompressionSessionInvalidate) }

    /// Nil when either half is missing or damaged: half an image is never returned.
    func join(_ sample: Data, isKeyFrame: Bool) -> CVPixelBuffer? {
        guard let halves = VideoHalves.unpack(sample) else { return nil }
        let samples = zip([halves.top, halves.bottom], formats).compactMap {
            VideoDisplayController.makeSampleBuffer(data: $0, formatDescription: $1, isKeyFrame: isKeyFrame)
        }
        guard samples.count == 2 else { return nil }
        let lock = NSLock()
        var images: [CVPixelBuffer?] = [nil, nil]
        for index in 0..<2 {
            VTDecompressionSessionDecodeFrame(sessions[index], sampleBuffer: samples[index],
                flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) { status, _, image, _, _ in
                guard status == noErr else { return }
                lock.lock(); images[index] = image; lock.unlock()
            }
        }
        sessions.forEach { VTDecompressionSessionWaitForAsynchronousFrames($0) }
        lock.lock(); defer { lock.unlock() }
        guard let top = images[0], let bottom = images[1], let result = VideoHalves.makeBuffer(from: pool),
              CVPixelBufferGetHeight(top) == heights[0], CVPixelBufferGetHeight(bottom) == heights[1],
              VideoHalves.copyLines(heights[0], from: top, at: 0, to: result, at: 0),
              VideoHalves.copyLines(heights[1], from: bottom, at: 0, to: result, at: heights[0]) else { return nil }
        return result
    }
}
