import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Decodes the companion's camera in hardware, always at the size the virtual camera
/// announces. Used from a single queue.
final class CameraDecoder {
    static let width = 1920, height = 1080
    let parameterSets: [Data]
    private let format: CMVideoFormatDescription
    private let session: VTDecompressionSession

    init?(parameterSets: [Data]) {
        guard let format = VideoDisplayController.makeFormatDescription(codec: VideoStreamConfiguration.h264,
                                                                       parameterSets: parameterSets) else { return nil }
        let size = CMVideoFormatDescriptionGetDimensions(format)
        guard (16...1920).contains(size.width), (16...1088).contains(size.height) else { return nil }
        let attributes = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: Self.width,
            kCVPixelBufferHeightKey: Self.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ] as [CFString: Any] as CFDictionary
        var session: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format,
            decoderSpecification: nil, imageBufferAttributes: attributes, outputCallback: nil,
            decompressionSessionOut: &session) == noErr, let session else { return nil }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        self.parameterSets = parameterSets
        self.format = format
        self.session = session
    }

    deinit { VTDecompressionSessionInvalidate(session) }

    func decode(_ sample: Data, isKeyFrame: Bool) -> CVPixelBuffer? {
        guard let buffer = VideoDisplayController.makeSampleBuffer(data: sample, formatDescription: format,
                                                                   isKeyFrame: isKeyFrame) else { return nil }
        var result: CVPixelBuffer?
        // Without the asynchronous flag this returns after the handler.
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: buffer, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr { result = image }
        }
        return status == noErr ? result : nil
    }
}
