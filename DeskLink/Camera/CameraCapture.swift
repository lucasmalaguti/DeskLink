import AVFoundation
import Foundation

enum CameraPermission {
    static var status: AVAuthorizationStatus { AVCaptureDevice.authorizationStatus(for: .video) }
    /// Asks the user; answers on any thread, whenever they do.
    static func request(_ answer: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .video, completionHandler: answer)
    }
}

/// This companion's own camera, on only while an app on the main Mac is using it.
/// Images go straight from the camera to the hardware encoder; none is stored.
final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    /// Main thread. Empty when the camera works.
    var onProblem: ((String) -> Void)?

    private let queue = DispatchQueue(label: "com.desklink.camera.capture", qos: .userInteractive,
                                      autoreleaseFrequency: .workItem)
    private let lock = NSLock()
    private var current: UUID? // Under the lock: nothing leaves this Mac after `stop` returns.
    private var isRequested: Bool { lock.lock(); defer { lock.unlock() }; return current != nil }

    // Everything below belongs to the queue.
    private var session: AVCaptureSession?
    private var observer: NSObjectProtocol?
    private var encoder: VideoCompressor?
    private var flow = VideoFlow()
    private var index = 0
    private var needsKeyFrame = true
    private var attempts = 0
    private var skipped = 0
    private var started: TimeInterval = 0

    /// Repeated calls while it is on change nothing.
    func start(format: CameraFormat, send: @escaping (Data, @escaping () -> Void) -> Void) {
        lock.lock()
        guard current == nil else { lock.unlock(); return }
        let token = UUID()
        current = token
        lock.unlock()
        queue.async {
            self.attempts = 0
            self.begin(token, format, send)
        }
    }

    func stop() {
        lock.lock()
        let wasOn = current != nil
        current = nil
        lock.unlock()
        guard wasOn else { return }
        queue.async { if !self.isRequested { self.end() } }
    }

    /// The main Mac finished with one image; there is room for another.
    func delivered() {
        queue.async { _ = self.flow.deliver(now: ProcessInfo.processInfo.systemUptime) }
    }

    func requestKeyFrame() { queue.async { self.needsKeyFrame = true } }

    private func isCurrent(_ token: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return current == token
    }

    private func begin(_ token: UUID, _ format: CameraFormat, _ send: @escaping (Data, @escaping () -> Void) -> Void) {
        guard isCurrent(token) else { return }
        end()
        do {
            let encoder = try VideoCompressor(CameraCapture.settings(for: format))
            encoder.onOutcome = { [weak self] _, outcome in
                guard let self else { return }
                guard case .image(let sample, _, let sets) = outcome, self.isCurrent(token) else {
                    self.queue.async { self.flow.finish() }
                    return
                }
                let packet = CameraPacket(parameterSets: sets, sample: sample).encoded
                self.queue.async {
                    guard self.isCurrent(token) else { return }
                    self.flow.depart(now: ProcessInfo.processInfo.systemUptime)
                    send(packet) { self.queue.async { self.flow.finish() } }
                }
            }
            self.encoder = encoder
            // Two on their way at most: a slow network lowers the frame rate, never delays the keyboard.
            flow = VideoFlow(confirmsDelivery: true, refreshRate: 60)
            index = 0; skipped = 0; needsKeyFrame = true
            started = ProcessInfo.processInfo.systemUptime
            let session = try makeSession(format)
            self.session = session
            observer = NotificationCenter.default.addObserver(
                forName: .AVCaptureSessionRuntimeError, object: session, queue: nil
            ) { [weak self] notification in
                let error = notification.userInfo?[AVCaptureSessionErrorKey] as? Error
                self?.queue.async { self?.fail(error?.localizedDescription ?? "unknown error", token, format, send) }
            }
            session.startRunning()
            guard session.isRunning else { throw Problem.unavailable }
            DeskLinkLogger.shared.info("Camera on: \(format.width) × \(format.height) at \(Int(format.frameRate)) fps, \(format.bitRate / 1_000_000) Mbit/s.")
            report("")
        } catch {
            fail(error.localizedDescription, token, format, send)
        }
    }

    private func fail(_ reason: String, _ token: UUID, _ format: CameraFormat,
                      _ send: @escaping (Data, @escaping () -> Void) -> Void) {
        end()
        guard isCurrent(token) else { return }
        attempts += 1
        DeskLinkLogger.shared.warning("Camera unavailable (attempt \(attempts)): \(reason)")
        report("The camera couldn't turn on: \(reason)")
        // The camera may still be leaving another app; after that, only a new request tries again.
        guard attempts < 4 else { return }
        queue.asyncAfter(deadline: .now() + 2) { self.begin(token, format, send) }
    }

    private func end() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        encoder?.invalidate()
        encoder = nil
        guard let session else { return }
        self.session = nil
        session.stopRunning()
        DeskLinkLogger.shared.info(String(format: "Camera off after %.0f s: %d images compressed, %d skipped by the network.",
                                          ProcessInfo.processInfo.systemUptime - started, index, skipped))
    }

    private func report(_ problem: String) {
        DispatchQueue.main.async { [weak self] in self?.onProblem?(problem) }
    }

    private enum Problem: LocalizedError {
        case missing, unavailable
        var errorDescription: String? {
            switch self {
            case .missing: return "this Mac has no built-in camera."
            case .unavailable: return "the camera didn't respond."
            }
        }
    }

    static func settings(for format: CameraFormat) -> VideoCompressor.Settings {
        // TCP loses nothing and images are skipped before compression, so complete ones are only
        // needed at the start and when asked for; the interval is a last resort.
        VideoCompressor.Settings(
            width: format.width, height: format.height,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, usesHEVC: false,
            frameRate: format.frameRate, bitRate: format.bitRate,
            keyFrameInterval: Int(format.frameRate * 30), keyFrameSeconds: 30,
            summary: "camera \(format.width) × \(format.height) at \(Int(format.frameRate)) fps"
        )
    }

    private func makeSession(_ format: CameraFormat) throws -> AVCaptureSession {
        // Never an iPhone or another camera which happens to be the system's default.
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified) else {
            throw Problem.missing
        }
        let session = AVCaptureSession()
        session.beginConfiguration()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        guard session.canAddInput(input) else { throw Problem.unavailable }
        session.addInput(input)
        let preset: AVCaptureSession.Preset = format.height > 720 ? .hd1920x1080 : .hd1280x720
        if session.canSetSessionPreset(preset) { session.sessionPreset = preset }
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: format.width,
            kCVPixelBufferHeightKey as String: format.height
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { throw Problem.unavailable }
        session.addOutput(output)
        session.commitConfiguration()
        limitFrameRate(of: device, to: format.frameRate)
        return session
    }

    /// AVFoundation raises an exception for a duration outside the ranges of the active format.
    private func limitFrameRate(of device: AVCaptureDevice, to rate: Double) {
        guard let range = device.activeFormat.videoSupportedFrameRateRanges.first(where: {
            $0.minFrameRate <= rate + 0.5 && $0.maxFrameRate >= rate - 0.5
        }), (try? device.lockForConfiguration()) != nil else { return }
        let duration = abs(range.maxFrameRate - rate) <= 0.5 ? range.minFrameDuration
            : abs(range.minFrameRate - rate) <= 0.5 ? range.maxFrameDuration
            : CMTime(value: 1, timescale: CMTimeScale(rate.rounded()))
        device.activeVideoMinFrameDuration = duration
        device.unlockForConfiguration()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let encoder, let image = CMSampleBufferGetImageBuffer(sampleBuffer), isRequested else { return }
        guard !flow.isFull else { skipped += 1; return }
        flow.begin()
        index += 1
        let status = encoder.encode(image, index: index,
                                    presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                                    forceKeyFrame: needsKeyFrame)
        if status == noErr { needsKeyFrame = false } else { flow.finish() }
    }
}
