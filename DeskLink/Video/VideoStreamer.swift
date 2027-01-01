import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

final class VideoStreamer: NSObject, SCStreamOutput, SCStreamDelegate {
    var onStatus: ((String) -> Void)?
    var onFailure: ((String) -> Void)?

    private let queue = DispatchQueue(label: "com.desklink.video.capture", qos: .userInteractive,
                                      autoreleaseFrequency: .workItem)
    private var stream: SCStream?
    private var encoder: VideoEncoder?
    private weak var connection: PeerConnection?
    private var flow = VideoFlow()
    private var keyFrameRequested = false
    private var loggedContentSize = false
    private var running = false
    private var generation = UUID()
    private var cadence = VideoCadenceMeter()
    private var requestedRefreshRate: Double = 60

    func start(
        displayID: CGDirectDisplayID,
        request: DisplayRequest,
        connection: PeerConnection,
        confirmsDelivery: Bool = false
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.startOnQueue(displayID: displayID, request: request, connection: connection,
                              confirmsDelivery: confirmsDelivery)
        }
    }

    /// The companion has this much less video to catch up with.
    func frameDelivered() {
        queue.async { [weak self] in
            guard let self, self.running,
                  let elapsed = self.flow.deliver(now: ProcessInfo.processInfo.systemUptime) else { return }
            self.cadence.recordDelivery(elapsed)
        }
    }

    /// The companion discarded its image (wake, local access) and cannot continue from it.
    func requestKeyFrame() {
        queue.async { [weak self] in self?.keyFrameRequested = true }
    }

    private func startOnQueue(displayID: CGDirectDisplayID, request: DisplayRequest, connection: PeerConnection,
                              confirmsDelivery: Bool) {
        stopOnQueue()
        flow = VideoFlow(confirmsDelivery: confirmsDelivery, refreshRate: request.videoRefreshRate)
        let generation = self.generation
        self.connection = connection
        running = true
        onStatus?("Preparing to capture \(request.videoSummary)…")

        SCShareableContent.getExcludingDesktopWindows(
            false,
            onScreenWindowsOnly: false
        ) { [weak self] content, error in
            guard let self else { return }
            self.queue.async {
                guard self.running, self.generation == generation else { return }
                if let error {
                    self.fail(error, otherwise: "macOS didn't allow the screen to be captured")
                    return
                }
                guard let display = content?.displays.first(where: {
                    $0.displayID == displayID
                }) else {
                    self.fail("The virtual display didn't appear to ScreenCaptureKit.")
                    return
                }
                self.configureAndStart(display: display, request: request)
            }
        }
    }

    func stop() {
        queue.async { [weak self] in self?.stopOnQueue() }
    }

    private func stopOnQueue() {
        generation = UUID()
        running = false
        connection = nil
        let stream = self.stream
        self.stream = nil
        encoder?.invalidate()
        encoder = nil
        flow = VideoFlow()
        keyFrameRequested = false
        loggedContentSize = false
        cadence = VideoCadenceMeter()
        stream?.stopCapture { error in
            if let error {
                DeskLinkLogger.shared.warning(
                    "Video capture did not stop cleanly: \(error.localizedDescription)"
                )
            }
        }
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard stream === self.stream, outputType == .screen,
              running,
              let imageBuffer = sampleBuffer.imageBuffer,
              let encoder else {
            return
        }

        if let report = cadence.reportIfDue(now: ProcessInfo.processInfo.systemUptime, interval: 2) {
            DeskLinkLogger.shared.info("Video rate — target \(requestedRefreshRate) fps; \(report). Still content can lower the capture rate.")
            let measuredStatus = "Target \(Int(requestedRefreshRate)) fps; \(report)"
            onStatus?(measuredStatus)
            connection?.send(kind: .videoStatus, payload: Data(measuredStatus.utf8))
        }
        logContentSizeOnce(sampleBuffer, imageBuffer)
        cadence.recordCapture(skipped: flow.isFull)
        guard !flow.isFull else { return }

        flow.begin()
        let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let forceKeyFrame = keyFrameRequested
        keyFrameRequested = false
        if !encoder.encode(imageBuffer, presentationTimeStamp: presentationTime, forceKeyFrame: forceKeyFrame) {
            flow.finish()
        }
    }

    /// Proves that a reduced image contains the whole monitor, without looking at it.
    private func logContentSizeOnce(_ sampleBuffer: CMSampleBuffer, _ imageBuffer: CVImageBuffer) {
        guard !loggedContentSize,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let value = info[.contentRect], let rect = CGRect(dictionaryRepresentation: value as! CFDictionary) else { return }
        loggedContentSize = true
        DeskLinkLogger.shared.info("Captured image: \(CVPixelBufferGetWidth(imageBuffer)) × \(CVPixelBufferGetHeight(imageBuffer)); content \(rect), scale \(info[.contentScale] ?? "?") of \(info[.scaleFactor] ?? "?").")
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [weak self] in
            guard let self, self.running, stream === self.stream else { return }
            self.fail(error, otherwise: "Video capture was interrupted")
        }
    }

    private func makeEncoder(for request: DisplayRequest) throws -> (VideoEncoder, DisplayRequest) {
        let onRequest = flow.confirmsDelivery
        do {
            return (try VideoEncoder(request: request, keyFramesOnRequest: onRequest), request)
        } catch where request.isSplit {
            DeskLinkLogger.shared.warning("Encoding in two halves is unavailable (\(error.localizedDescription)); sending the whole image, up to 60 fps.")
            let whole = request.withoutHalves
            flow = VideoFlow(confirmsDelivery: onRequest, refreshRate: whole.videoRefreshRate)
            return (try VideoEncoder(request: whole, keyFramesOnRequest: onRequest), whole)
        }
    }

    private func configureAndStart(display: SCDisplay, request wanted: DisplayRequest) {
        let generation = self.generation
        do {
            let (encoder, request) = try makeEncoder(for: wanted)
            requestedRefreshRate = request.videoRefreshRate
            self.encoder = encoder
            encoder.onEncodedFrame = { [weak self] configuration, frame in
                guard let self else { return }
                self.queue.async {
                    guard self.running, self.generation == generation, let connection = self.connection else { return }
                    self.cadence.recordEncoded()
                    if let configuration,
                       let data = try? JSONEncoder.deskLink.encode(configuration) {
                        connection.send(kind: .videoConfiguration, payload: data)
                    }
                    self.flow.depart(now: ProcessInfo.processInfo.systemUptime)
                    connection.send(
                        kind: .videoFrame,
                        payload: frame.encoded
                    ) { [weak self] in
                        self?.queue.async { [weak self] in
                            guard let self, self.generation == generation else { return }
                            self.cadence.recordSent()
                            self.flow.finish()
                        }
                    }
                }
            }
            encoder.onEncodingFailure = { [weak self] message in
                self?.queue.async { [weak self] in
                    guard let self, self.generation == generation else { return }
                    self.flow.finish()
                    DeskLinkLogger.shared.warning(message)
                }
            }

            let configuration = SCStreamConfiguration()
            configuration.width = request.videoWidth
            configuration.height = request.videoHeight
            configuration.scalesToFit = request.videoWidth != request.pixelWidth
            configuration.minimumFrameInterval = request.captureFrameInterval
            configuration.queueDepth = 3
            configuration.pixelFormat = request.capturePixelFormat
            configuration.showsCursor = true
            configuration.capturesAudio = false

            let filter = SCContentFilter(display: display, excludingWindows: [])
            let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            self.stream = stream

            stream.startCapture { [weak self] error in
                guard let self else { return }
                self.queue.async {
                    guard self.running, self.generation == generation else { return }
                    if let error {
                        self.fail(error, otherwise: "The video couldn't start")
                    } else {
                        let message = "Video configured: \(request.videoSummary). Waiting for a measurement."
                        DeskLinkLogger.shared.info(message)
                        self.onStatus?(message)
                        self.connection?.send(kind: .videoStatus, payload: Data(message.utf8))
                    }
                }
            }
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func fail(_ error: Error, otherwise: String) {
        let moved = AppRelocation.current.hasMoved
        DeskLinkLogger.shared.info("macOS answered the capture request: \(error.localizedDescription) (app moved while open=\(moved)).")
        fail(ScreenCaptureFailure.message(for: error, appMoved: moved, otherwise: otherwise))
    }

    private func fail(_ message: String) {
        DeskLinkLogger.shared.error("Video: \(message)")
        connection?.send(kind: .videoError, payload: Data(message.utf8))
        onFailure?(message)
        stopOnQueue()
    }
}
