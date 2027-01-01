import AVFoundation
import Foundation

/// Asks the companion for its camera while an app on this Mac uses the virtual one, and
/// not a moment longer than necessary.
///
/// The system tells when somebody opens the camera. It cannot tell when they close it,
/// because giving it images counts as using it too. A camera which only takes images during
/// the use tells by refusing them. For the other kind, the images pause for about 5 ms every
/// few seconds, at a moment when the camera has nothing to show.
final class CameraReceiver {
    /// Main thread, only when it changes.
    var onStatus: ((CameraStatus) -> Void)?

    struct Timing {
        var tick: TimeInterval = 1
        var check: TimeInterval = 3
        /// Without knowing the camera's clock, about one check in seven shows its waiting image once.
        var blindCheck: TimeInterval = 15
        var stall: TimeInterval = 1
        /// How long the camera refuses images before the question whether anyone uses it.
        var refusal: TimeInterval = 0.4
        var search: TimeInterval = 5
    }

    private let queue = DispatchQueue(label: "com.desklink.camera.receiver", qos: .userInteractive,
                                      autoreleaseFrequency: .workItem)
    private let limit = AudioWorkLimit(maximum: 6)
    private let output: VirtualCamera
    private let timing: Timing
    private let authorization: () -> AVAuthorizationStatus
    private let requestAccess: (@escaping (Bool) -> Void) -> Void

    // Everything below belongs to the queue.
    private var offered = false
    private var asking = false
    private var wanted = false
    private var feeding = false
    private var opened: UInt64?
    private var decoder: CameraDecoder?
    private var lastImage: CVPixelBuffer?
    private var lastImageTime: TimeInterval = 0
    private var refusedSince: TimeInterval?
    private var lastCheck: TimeInterval = 0
    private var lastSearch: TimeInterval = 0
    private var lastKeyFrameRequest: TimeInterval = 0
    private var timer: DispatchSourceTimer?
    private var checkTimer: DispatchSourceTimer?
    private var reported: CameraStatus?
    private var shown = 0
    private var rhythm = CameraRhythm()
    private var wantedSince: TimeInterval = 0

    init(output: VirtualCamera = InstalledVirtualCamera(), timing: Timing = Timing(),
         authorization: @escaping () -> AVAuthorizationStatus = { CameraPermission.status },
         requestAccess: @escaping (@escaping (Bool) -> Void) -> Void = CameraPermission.request) {
        self.output = output
        self.timing = timing
        self.authorization = authorization
        self.requestAccess = requestAccess
        output.onUseChange = { [weak self] time in self?.useChanged(at: time) }
    }

    /// The companion's user allowed, or no longer allows, the use of its camera.
    func setOffered(_ offered: Bool) {
        queue.async {
            guard self.offered != offered else { return }
            self.offered = offered
            if offered { self.begin() } else { self.release() }
        }
    }

    private func begin() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + timing.tick, repeating: timing.tick, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
        evaluate()
    }

    func stop() { setOffered(false) }

    /// Called again after a click on this Mac, or when its settings may have changed.
    func recheck() { queue.async { self.evaluate() } }

    /// `done` is called exactly once, whatever becomes of the image.
    func receive(_ data: Data, done: @escaping () -> Void) {
        guard limit.acquire() else { done(); return }
        queue.async {
            defer { self.limit.release(); done() }
            guard self.wanted else { return }
            guard let packet = CameraPacket(data: data) else { self.requestKeyFrame(); return }
            if let sets = packet.parameterSets, self.decoder?.parameterSets != sets {
                self.decoder = CameraDecoder(parameterSets: sets)
            }
            guard let image = self.decoder?.decode(packet.sample, isKeyFrame: packet.parameterSets != nil) else {
                self.decoder = nil
                self.requestKeyFrame()
                return
            }
            self.show(image)
        }
    }

    private func show(_ image: CVPixelBuffer) {
        lastImage = image
        lastImageTime = ProcessInfo.processInfo.systemUptime
        rhythm.record(lastImageTime)
        if !feeding {
            guard output.open() else {
                report("“\(output.name)” didn't accept the image. Quit and reopen the app that uses the camera.")
                return
            }
            feeding = true
            refusedSince = nil
            lastCheck = lastImageTime
        }
        if output.show(image) {
            shown += 1
            refusedSince = nil
        } else if output.takesOnlyWhileInUse {
            // Its queue took about ten images after the last app left, and nobody saw them.
            let since = refusedSince ?? lastImageTime
            refusedSince = since
            if lastImageTime - since >= timing.refusal {
                refusedSince = nil
                check()
                return
            }
        }
        report("On. An app on the main Mac is using the companion's camera.")
    }

    private func useChanged(at time: UInt64) {
        guard offered, !feeding else { return }
        // Its images follow a 60 Hz clock which starts together with the first app.
        opened = output.isInUse ? (wanted ? opened : time) : nil
        evaluate()
    }

    private func evaluate() {
        guard offered, !asking else { return }
        lastSearch = ProcessInfo.processInfo.systemUptime
        switch authorization() {
        case .authorized: break
        case .notDetermined:
            // The user has just turned the option on, or connected with it on.
            asking = true
            report("Allow the camera on the main Mac: macOS is asking on its screen.")
            requestAccess { [weak self] _ in
                self?.queue.async { self?.asking = false; self?.evaluate() }
            }
            return
        default:
            pause("On the main Mac, allow DeskLink in System Settings → Privacy & Security → Camera.")
            return
        }
        guard output.find(on: queue) else {
            pause("No virtual camera was found on the main Mac. Install TetherCam there and allow its camera once. It doesn't need to stay open.")
            return
        }
        guard !output.isTaken else {
            pause("OBS is open on the main Mac and may be using the virtual camera. Quit OBS to use the companion's camera.")
            return
        }
        guard !feeding else { return }
        setWanted(output.isInUse)
    }

    private func setWanted(_ value: Bool) {
        if value, !wanted {
            wantedSince = ProcessInfo.processInfo.systemUptime
            shown = 0
            rhythm = CameraRhythm()
            DeskLinkLogger.shared.info("Virtual camera opened by an app: asking for the companion's camera.")
        } else if !value, wanted {
            DeskLinkLogger.shared.info(String(format: "Virtual camera no longer used: companion's camera released after %.0f s and %d images; %@.",
                                              ProcessInfo.processInfo.systemUptime - wantedSince, shown, rhythm.summary))
        }
        if !value {
            closeOutput()
            decoder = nil
            opened = nil
        }
        wanted = value
        report(value ? "Turning on the companion's camera…" : "Ready. Choose “\(output.name)” in an app on the main Mac. The camera turns on only while it's in use.")
    }

    /// Something on this Mac prevents the use; keep looking while the companion offers it.
    private func pause(_ message: String) {
        closeOutput()
        decoder = nil
        opened = nil
        wanted = false
        report(message)
    }

    private func release() {
        timer?.cancel(); timer = nil
        if wanted { setWanted(false) } else { closeOutput() }
        output.forget()
        asking = false
        report("Not shared. Turn on the camera in DeskLink on the companion Mac.")
        reported = nil // The next session starts by saying how things are.
    }

    private func closeOutput() {
        checkTimer?.cancel(); checkTimer = nil
        lastImage = nil
        guard feeding else { return }
        feeding = false
        output.close()
    }

    private func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        if feeding, now - lastImageTime > timing.stall {
            // Better the camera's own waiting image than a frozen face. Also tells the truth
            // about who uses it, as soon as the system updates it.
            closeOutput()
            report("Waiting for images from the companion's camera…")
            queue.asyncAfter(deadline: .now() + 0.05) { self.evaluate() }
        } else if feeding, !output.takesOnlyWhileInUse, checkTimer == nil, now - lastCheck >= (opened == nil ? timing.blindCheck : timing.check) {
            scheduleCheck()
        } else if now - lastSearch >= timing.search {
            evaluate()
        }
    }

    private static let period: UInt64 = 16_666_667 // The camera of OBS shows an image 60 times per second.
    /// Measured: a pause is never seen if it also ends before the next one. It takes up to 6 ms.
    private static let safeStart: ClosedRange<UInt64> = 1_000_000...9_000_000

    private func scheduleCheck(attempt: Int = 0) {
        checkTimer?.cancel()
        let now = DispatchTime.now().uptimeNanoseconds
        var target = now
        if let opened, now > opened {
            target = opened + ((now - opened) / Self.period + 1) * Self.period + 4_000_000
        }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: DispatchTime(uptimeNanoseconds: target), leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in
            guard let self, self.feeding else { return }
            self.checkTimer?.cancel(); self.checkTimer = nil
            if let opened = self.opened {
                let phase = (DispatchTime.now().uptimeNanoseconds - opened) % Self.period
                // Decoding may have been in the way. Later is better than visible.
                guard Self.safeStart.contains(phase) || attempt >= 20 else { self.scheduleCheck(attempt: attempt + 1); return }
            }
            self.check()
        }
        checkTimer = timer
        timer.resume()
    }

    /// Takes this app out for a moment to see whether anyone else is there.
    private func check() {
        lastCheck = ProcessInfo.processInfo.systemUptime
        output.close()
        // Alone, the answer changed within 1.3 ms in 360 measurements. When the camera refuses
        // images nobody is watching them, and there is time for a slower answer.
        let limit = DispatchTime.now().uptimeNanoseconds + (output.takesOnlyWhileInUse ? 20_000_000 : 2_000_000)
        while output.isInUse {
            guard DispatchTime.now().uptimeNanoseconds < limit else {
                guard output.open() else {
                    feeding = false // The next image tries again.
                    return
                }
                if let lastImage { _ = output.show(lastImage) }
                return
            }
            usleep(200)
        }
        feeding = false
        setWanted(false)
    }

    private func requestKeyFrame() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastKeyFrameRequest > 0.5 else { return }
        lastKeyFrameRequest = now
        let status = CameraStatus(wanted: true, message: reported?.message ?? "", keyFrame: true)
        DispatchQueue.main.async { [weak self] in self?.onStatus?(status) }
    }

    private func report(_ message: String) {
        let status = CameraStatus(wanted: wanted, message: message)
        guard status != reported else { return }
        reported = status
        DispatchQueue.main.async { [weak self] in self?.onStatus?(status) }
    }
}

/// Tells a stall on the way from the companion from one inside the app which uses the camera.
struct CameraRhythm {
    private(set) var longest: TimeInterval = 0
    private(set) var stalls = 0
    private var last: TimeInterval?

    mutating func record(_ now: TimeInterval) {
        if let last {
            longest = max(longest, now - last)
            if now - last > 0.15 { stalls += 1 }
        }
        last = now
    }

    var summary: String {
        String(format: "longest gap between images %.0f ms, %d above 150 ms", longest * 1_000, stalls)
    }
}
