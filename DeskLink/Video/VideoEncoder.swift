import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

enum VideoEncoderError: LocalizedError {
    case creationFailed(OSStatus)
    case preparationFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .creationFailed(let status):
            return "The video encoder couldn't start (\(status))."
        case .preparationFailed(let status):
            return "The video encoder didn't become ready (\(status))."
        }
    }
}

private let deskLinkCompressionCallback: VTCompressionOutputCallback = {
    outputCallbackRefCon,
    sourceFrameRefCon,
    status,
    _,
    sampleBuffer in
    guard let outputCallbackRefCon else { return }
    Unmanaged<VideoCompressor>
        .fromOpaque(outputCallbackRefCon)
        .takeUnretainedValue()
        .handle(index: Int(bitPattern: sourceFrameRefCon), status: status, sampleBuffer: sampleBuffer)
}

/// One hardware encoder: for the whole image, for one of its halves, or for the camera.
final class VideoCompressor {
    struct Settings {
        let width: Int
        let height: Int
        let pixelFormat: OSType
        let usesHEVC: Bool
        let frameRate: Double
        let bitRate: Int
        let keyFrameInterval: Int
        let keyFrameSeconds: Double
        let summary: String
        /// Names a half, which then never changes to another codec by itself.
        var label: String? = nil
    }

    /// Called exactly once for each accepted image, on a VideoToolbox thread.
    var onOutcome: ((Int, VideoPartAssembler.Part) -> Void)?

    private var session: VTCompressionSession?
    private(set) var usesHardwareAcceleration = false
    // Twice as fast as H.264 here, which could not sustain 60 fps at a panel's native size.
    private(set) var usesHEVC: Bool

    /// `label` names a half; its height is then smaller than the request's.
    convenience init(request: DisplayRequest, height: Int, label: String?, keyFramesOnRequest: Bool) throws {
        let bitRate = request.quality.bitRate(
            forPixelWidth: request.videoWidth,
            height: request.videoHeight,
            refreshRate: request.videoRefreshRate
        )
        // Halves receive their complete frames together, from VideoEncoder, before this limit.
        let margin = label == nil ? 1 : 2
        try self.init(Settings(
            width: request.videoWidth, height: height, pixelFormat: request.capturePixelFormat,
            usesHEVC: request.isSharp, frameRate: request.videoRefreshRate,
            bitRate: bitRate * height / request.videoHeight,
            keyFrameInterval: request.keyFrameInterval(onRequest: keyFramesOnRequest) * margin,
            keyFrameSeconds: request.keyFrameSeconds(onRequest: keyFramesOnRequest) * Double(margin),
            summary: request.videoSummary, label: label
        ))
    }

    init(_ settings: Settings) throws {
        let label = settings.label
        usesHEVC = settings.usesHEVC

        let encoderSpecification = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: true
        ] as CFDictionary
        let imageBufferAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: settings.pixelFormat,
            kCVPixelBufferWidthKey: settings.width,
            kCVPixelBufferHeightKey: settings.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]

        var createdSession: VTCompressionSession?
        func create(_ codec: CMVideoCodecType) -> OSStatus {
            VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(settings.width),
                height: Int32(settings.height),
                codecType: codec,
                encoderSpecification: encoderSpecification,
                imageBufferAttributes: imageBufferAttributes as CFDictionary,
                compressedDataAllocator: nil,
                outputCallback: deskLinkCompressionCallback,
                refcon: Unmanaged.passUnretained(self).toOpaque(),
                compressionSessionOut: &createdSession
            )
        }
        var status = create(usesHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264)
        if usesHEVC, status != noErr, label == nil {
            DeskLinkLogger.shared.warning("HEVC encoder unavailable (\(status)); using H.264.")
            usesHEVC = false
            status = create(kCMVideoCodecType_H264)
        }
        guard status == noErr, let createdSession else {
            throw VideoEncoderError.creationFailed(status)
        }
        session = createdSession

        set(kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ProfileLevel, value: usesHEVC ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel)
        if usesHEVC { set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue) }
        set(kVTCompressionPropertyKey_ExpectedFrameRate, value: settings.frameRate as CFNumber)
        set(kVTCompressionPropertyKey_AverageBitRate, value: settings.bitRate as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, value: settings.keyFrameInterval as CFNumber)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: settings.keyFrameSeconds as CFNumber)

        let prepareStatus = VTCompressionSessionPrepareToEncodeFrames(createdSession)
        guard prepareStatus == noErr else {
            invalidate()
            throw VideoEncoderError.preparationFailed(prepareStatus)
        }
        var hardware: Unmanaged<CFTypeRef>?
        if VTSessionCopyProperty(createdSession,
            key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
            allocator: kCFAllocatorDefault, valueOut: &hardware) == noErr {
            usesHardwareAcceleration = (hardware?.takeRetainedValue() as? NSNumber)?.boolValue ?? false
        }
        DeskLinkLogger.shared.info("Encoder \(usesHEVC ? "HEVC" : "H.264")\(label.map { " (\($0))" } ?? ""): hardware=\(usesHardwareAcceleration); target \(settings.summary).")
    }

    deinit {
        invalidate()
    }

    /// Without `noErr` there will be no outcome for this image.
    func encode(_ pixelBuffer: CVPixelBuffer, index: Int, presentationTimeStamp: CMTime, forceKeyFrame: Bool) -> OSStatus {
        guard let session else { return kVTInvalidSessionErr }
        return VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTimeStamp,
            duration: .invalid,
            frameProperties: forceKeyFrame ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
            sourceFrameRefcon: UnsafeMutableRawPointer(bitPattern: index),
            infoFlagsOut: nil
        )
    }

    func invalidate() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }

    fileprivate func handle(index: Int, status: OSStatus, sampleBuffer: CMSampleBuffer?) {
        guard status == noErr, let sampleBuffer, CMSampleBufferDataIsReady(sampleBuffer) else {
            onOutcome?(index, .failure("The encoder dropped a frame (\(status))."))
            return
        }
        guard let encodedSample = sampleData(from: sampleBuffer) else {
            onOutcome?(index, .failure("A compressed frame couldn't be read."))
            return
        }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: false
        ) as? [[CFString: Any]]
        let isKeyFrame = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        onOutcome?(index, .image(encodedSample, isKeyFrame: isKeyFrame,
                                 parameterSets: isKeyFrame ? parameterSets(from: sampleBuffer) : nil))
    }

    private func set(_ key: CFString, value: CFTypeRef) {
        guard let session else { return }
        let status = VTSessionSetProperty(session, key: key, value: value)
        if status != noErr {
            DeskLinkLogger.shared.warning(
                "VideoToolbox did not accept \(key) (\(status)); using the available default."
            )
        }
    }

    private func sampleData(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes { bytes -> OSStatus in
            guard let baseAddress = bytes.baseAddress else { return kCMBlockBufferBadLengthParameterErr }
            return CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: length,
                destination: baseAddress
            )
        }
        return status == kCMBlockBufferNoErr ? data : nil
    }

    private func parameterSets(from sampleBuffer: CMSampleBuffer) -> [Data]? {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            return nil
        }

        let parameterSet = usesHEVC ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex
            : CMVideoFormatDescriptionGetH264ParameterSetAtIndex
        var count = 0
        var headerLength: Int32 = 0
        let countStatus = parameterSet(
            description,
            0,
            nil,
            nil,
            &count,
            &headerLength
        )
        guard countStatus == noErr, count >= (usesHEVC ? 3 : 2), headerLength == 4 else { return nil }

        var parameterSets: [Data] = []
        for index in 0..<count {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let status = parameterSet(
                description,
                index,
                &pointer,
                &size,
                nil,
                nil
            )
            guard status == noErr, let pointer else { return nil }
            parameterSets.append(Data(bytes: pointer, count: size))
        }

        return parameterSets
    }
}

final class VideoEncoder {
    /// Exactly one of these follows each image accepted by `encode`, in order. Both run
    /// on a VideoToolbox thread and must not call the encoder back.
    var onEncodedFrame: ((VideoStreamConfiguration?, VideoFrameMessage) -> Void)?
    var onEncodingFailure: ((String) -> Void)?

    private let request: DisplayRequest
    private let compressors: [VideoCompressor]
    private let heights: [Int]
    private let pools: [CVPixelBufferPool]
    private let keyFrameInterval: Int
    private let lock = NSLock()
    private var assembler: VideoPartAssembler
    private var lastIndex = 0
    private var sequenceNumber: UInt64 = 0
    private var imagesSinceKeyFrame = Int.max

    var usesHardwareAcceleration: Bool { compressors.allSatisfy(\.usesHardwareAcceleration) }
    private var isSplit: Bool { compressors.count > 1 }

    init(request: DisplayRequest, keyFramesOnRequest: Bool = false) throws {
        self.request = request
        keyFrameInterval = request.keyFrameInterval(onRequest: keyFramesOnRequest)
        if request.isSplit {
            let top = VideoHalves.topHeight(of: request.videoHeight)
            heights = [top, request.videoHeight - top]
            pools = heights.compactMap { VideoHalves.makePool(width: request.videoWidth, height: $0) }
            guard pools.count == 2 else { throw VideoEncoderError.creationFailed(kCVReturnAllocationFailed) }
        } else {
            heights = [request.videoHeight]
            pools = []
        }
        assembler = VideoPartAssembler(parts: heights.count)
        let labels = heights.count > 1 ? ["top half", "bottom half"] : [nil]
        compressors = try zip(heights, labels).map {
            try VideoCompressor(request: request, height: $0, label: $1, keyFramesOnRequest: keyFramesOnRequest)
        }
        for (part, compressor) in compressors.enumerated() {
            compressor.onOutcome = { [weak self] index, outcome in self?.finish(index, part: part, outcome) }
        }
    }

    deinit {
        invalidate()
    }

    /// False: the image was not accepted and nothing else will be reported about it.
    @discardableResult
    func encode(_ pixelBuffer: CVPixelBuffer, presentationTimeStamp: CMTime, forceKeyFrame: Bool = false) -> Bool {
        var images = [pixelBuffer]
        if isSplit {
            guard let halves = split(pixelBuffer) else {
                DeskLinkLogger.shared.warning("A video frame could not be split.")
                return false
            }
            images = halves
        }
        lock.lock()
        lastIndex += 1
        let index = lastIndex
        assembler.begin(index)
        var keyFrame = forceKeyFrame
        if isSplit {
            // Each half would otherwise choose its own moment for a complete frame.
            keyFrame = keyFrame || assembler.needsKeyFrame || imagesSinceKeyFrame >= keyFrameInterval
            imagesSinceKeyFrame = keyFrame ? 1 : imagesSinceKeyFrame + 1
        }
        lock.unlock()
        for (part, compressor) in compressors.enumerated() {
            let status = compressor.encode(images[part], index: index, presentationTimeStamp: presentationTimeStamp,
                                           forceKeyFrame: keyFrame)
            if status != noErr { finish(index, part: part, .failure("A video frame couldn't be encoded (\(status)).")) }
        }
        return true
    }

    func invalidate() {
        compressors.forEach { $0.invalidate() }
    }

    private func split(_ image: CVPixelBuffer) -> [CVPixelBuffer]? {
        var line = 0
        var halves: [CVPixelBuffer] = []
        for (pool, height) in zip(pools, heights) {
            guard let half = VideoHalves.makeBuffer(from: pool),
                  VideoHalves.copyLines(height, from: image, at: line, to: half, at: 0) else { return nil }
            halves.append(half)
            line += height
        }
        return halves
    }

    /// Reports while holding the lock: the halves finish on different threads, and two
    /// consecutive images must not overtake each other.
    private func finish(_ index: Int, part: Int, _ outcome: VideoPartAssembler.Part) {
        lock.lock()
        defer { lock.unlock() }
        let samples: [Data], sets: [[Data]], isKeyFrame: Bool
        switch assembler.finish(index, part: part, outcome) {
        case nil: return
        case .failure(let message): onEncodingFailure?(message); return
        case .image(let data, let key, let parameterSets): (samples, isKeyFrame, sets) = (data, key, parameterSets)
        }
        var configuration: VideoStreamConfiguration?
        if isKeyFrame, sets.count == compressors.count {
            configuration = VideoStreamConfiguration(
                codec: compressors[0].usesHEVC ? VideoStreamConfiguration.hevc : VideoStreamConfiguration.h264,
                pixelWidth: request.videoWidth,
                pixelHeight: request.videoHeight,
                parameterSets: sets[0],
                refreshRate: request.videoRefreshRate,
                topHeight: isSplit ? heights[0] : nil,
                bottomParameterSets: isSplit ? sets[1] : nil
            )
        }
        sequenceNumber &+= 1
        onEncodedFrame?(configuration, VideoFrameMessage(
            sequenceNumber: sequenceNumber,
            isKeyFrame: isKeyFrame,
            encodedSample: isSplit ? VideoHalves.pack(samples[0], samples[1]) : samples[0]
        ))
    }
}
