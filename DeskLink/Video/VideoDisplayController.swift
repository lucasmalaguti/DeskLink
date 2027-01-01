import AVFoundation
import AppKit
import CoreMedia
import Foundation

enum DedicatedVideoPresentation {
    // autoHideMenuBar reveals this Mac's own menu when the local cursor reaches
    // the edge. Only the main Mac's captured menu should be visible while dedicated.
    static let options: NSApplication.PresentationOptions = [.hideDock, .hideMenuBar]
    // Cover local menu/status windows even when an accessory app temporarily
    // loses presentation ownership. Stay below pop-up/system security windows.
    static let windowLevel = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)

    static func videoFrame(in bounds: CGRect, safeAreaInsets: NSEdgeInsets) -> CGRect {
        // A remote monitor occupies the ENTIRE panel. The physical camera cutout
        // is not a reason to shrink the image or reserve a second menu strip.
        bounds
    }
}

private final class DeskLinkVideoView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()
    private let diagnostics = NSTextField(wrappingLabelWithString: "")
    private let notice = NSTextField(wrappingLabelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resize
        layer?.addSublayer(displayLayer)
        diagnostics.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        diagnostics.textColor = .white
        diagnostics.backgroundColor = NSColor.black.withAlphaComponent(0.8)
        diagnostics.drawsBackground = true
        diagnostics.isSelectable = false
        diagnostics.isHidden = true
        addSubview(diagnostics)
        notice.font = .systemFont(ofSize: 20, weight: .medium)
        notice.textColor = NSColor.white.withAlphaComponent(0.85)
        notice.alignment = .center
        notice.isSelectable = false
        // Readable over a frozen last image; invisible over the black panel.
        notice.drawsBackground = true
        notice.backgroundColor = NSColor.black.withAlphaComponent(0.8)
        notice.isHidden = true
        addSubview(notice)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = DedicatedVideoPresentation.videoFrame(in: bounds, safeAreaInsets: NSEdgeInsets())
        CATransaction.commit()
        // In the panel's native resolution the same point size would look much smaller.
        let scale = max(1, bounds.width / 2048)
        diagnostics.font = .monospacedSystemFont(ofSize: 11 * scale, weight: .medium)
        notice.font = .systemFont(ofSize: 20 * scale, weight: .medium)
        diagnostics.frame = CGRect(x: 12, y: 12, width: max(0, min(900 * scale, bounds.width - 24)), height: 90 * scale)
        let noticeWidth = max(0, min(640 * scale, bounds.width - 48))
        let noticeHeight = min(bounds.height, notice.sizeThatFits(
            NSSize(width: noticeWidth, height: .greatestFiniteMagnitude)).height)
        notice.frame = CGRect(x: bounds.midX - noticeWidth / 2, y: bounds.midY - noticeHeight / 2,
                              width: noticeWidth, height: noticeHeight)
    }

    /// Shown over the black panel while there is no remote image to look at.
    func showNotice(_ text: String?) {
        notice.stringValue = text ?? ""
        notice.isHidden = text == nil
        needsLayout = true
    }

    func showDiagnostics(_ text: String, visible: Bool) {
        if diagnostics.stringValue == text && diagnostics.isHidden == !visible { return }
        diagnostics.stringValue = text
        diagnostics.isHidden = !visible
        needsLayout = true
    }
}

/// Borderless NSWindow instances cannot receive keyboard focus by default.
private final class DeskLinkVideoWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // Do not let AppKit push this borderless monitor below the local menu.
        frameRect
    }
}

/// Optional diagnostic clock synchronized to the screen containing this view.
/// Callback rate is reported separately from video frames: neither is invented
/// from the configured target. Invalidated whenever local access is restored.
@available(macOS 14.0, *)
private final class VideoScreenClock: NSObject {
    private var link: CADisplayLink?
    private var ticks = 0
    private var started = ProcessInfo.processInfo.systemUptime

    init(view: NSView, maximumFPS: Int) {
        super.init()
        let link = view.displayLink(target: self, selector: #selector(tick))
        let rate = Float(max(1, min(maximumFPS, 120)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ sender: CADisplayLink) { ticks += 1 }

    func sample() -> String {
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - started
        guard elapsed >= 0.5 else { return "Display clock: measuring…" }
        let result = String(format: "Display clock: %.1f updates/s (AppKit)", Double(ticks) / elapsed)
        ticks = 0
        started = now
        return result
    }

    func invalidate() { link?.invalidate(); link = nil }
}

final class VideoDisplayController {
    var onDiagnostics: ((String) -> Void)?
    var onFailure: ((String) -> Void)?
    /// The dedicated panel was presented again: restore whatever else macOS undid.
    var onPresented: (() -> Void)?
    var onCursorReappeared: (() -> Void)?
    /// Called on the render queue: the current image was discarded and only a
    /// complete frame can start a new one.
    var onNeedsKeyFrame: (() -> Void)?

    private let renderQueue = DispatchQueue(label: "com.desklink.video.render", qos: .userInteractive,
                                           autoreleaseFrequency: .workItem)
    private var formatDescription: CMVideoFormatDescription?
    private var configuredSize = CGSize.zero
    private var window: NSWindow?
    private var videoView: DeskLinkVideoView?
    private let cursor = LocalCursor()
    private let panel: ClientPanel
    private var imageSize: (width: Int, height: Int)?
    private var previousPresentationOptions: NSApplication.PresentationOptions?
    private var previousMenuBarVisible: Bool?
    private var sleeping = false
    private var notice: String?
    private var localAccess = false
    private var sessionInactive = false
    private var appObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var presentationRetry: DispatchWorkItem?
    private let epochLock = NSLock()
    private var renderEpoch: UInt64 = 0
    private var streamConfiguration: VideoStreamConfiguration?
    private var configurationRevision: UInt64 = 0
    // Accessed only on renderQueue; a flushed decoder needs a new keyframe.
    private var decoderEpoch: UInt64 = 0
    private var awaitingKeyFrame = true
    private var lastKeyFrameRequest = -TimeInterval.infinity
    // Also on renderQueue: only for an image received in two halves.
    private var halves: VideoStreamConfiguration?
    private var joiner: VideoJoiner?
    private var joinerFailures = 0
    private var joinedFormat: CMVideoFormatDescription?
    private var imageHidden = false // Protected by epochLock.
    private var metricsTimer: Timer?
    private var metricsRequest: UUID?
    private var rendererMeter = VideoRendererMeter()
    private var enqueuedFrames = 0
    private var previousEnqueuedFrames = 0
    private var previousMetricsTime: TimeInterval?
    private var metricsLogCounter = 0
    private var senderStatus = ""
    private var targetRefreshRate: Double?
    private var screenClock: AnyObject?

    init(panel: ClientPanel = .shared) { self.panel = panel }

    #if DESKLINK_RESOURCE_TESTS
    // Test-only window: exercises the production decoder without dedicating
    // the desktop, hiding its cursor/menu or capturing any input.
    func presentResourceTestWindow() {
        let view = DeskLinkVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 208))
        let panel = NSWindow(contentRect: view.frame.offsetBy(dx: 80, dy: 80),
                             styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "DeskLink: memory test (2 min)"
        panel.isReleasedWhenClosed = false
        panel.contentView = view
        self.videoView = view
        self.window = panel
        isResourceTest = true
        panel.orderFrontRegardless()
        startMetrics()
    }

    private var isResourceTest = false
    var resourceTestEnqueuedFrames: Int { enqueuedFrames }
    #endif

    func setSleeping(_ sleeping: Bool) {
        onMain {
            guard self.sleeping != sleeping else { return }
            self.sleeping = sleeping
            if sleeping { self.stopScreenClock() }
            self.resetDisplayedImage()
            self.videoView?.displayLayer.isHidden = sleeping
            if !sleeping { self.reassertPresentation() }
        }
    }

    func setNotice(_ text: String?) {
        onMain {
            guard self.notice != text else { return }
            self.notice = text
            self.videoView?.showNotice(text)
        }
    }

    func setLocalAccess(_ enabled: Bool) {
        onMain {
            guard self.localAccess != enabled else { return }
            self.localAccess = enabled
            self.resetDisplayedImage()
            if enabled {
                self.stopScreenClock()
                self.presentationRetry?.cancel()
                self.window?.orderOut(nil)
                self.restoreLocalPresentation()
            } else {
                self.reassertPresentation()
            }
        }
    }

    func present() {
        onMain {
            guard self.window == nil else {
                self.reassertPresentation()
                return
            }
            let screen = DisplayRequest.preferredClientScreen()
            guard let screen else {
                self.onFailure?("This Mac's display couldn't be found.")
                return
            }

            let videoView = DeskLinkVideoView(frame: NSRect(origin: .zero, size: screen.frame.size))
            let window = DeskLinkVideoWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false,
                screen: screen
            )
            window.backgroundColor = .black
            window.identifier = NSUserInterfaceItemIdentifier("DeskLinkDedicatedDisplay")
            window.isOpaque = true
            window.hasShadow = false
            window.level = DedicatedVideoPresentation.windowLevel
            window.hidesOnDeactivate = false
            window.isReleasedWhenClosed = false
            window.isExcludedFromWindowsMenu = true
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.contentView = videoView
            window.setFrame(screen.frame, display: true)
            self.previousPresentationOptions = NSApp.presentationOptions
            self.previousMenuBarVisible = NSMenu.menuBarVisible()
            self.videoView = videoView
            videoView.displayLayer.isHidden = self.sleeping
            videoView.showNotice(self.notice)
            self.window = window
            self.observePresentationChanges()
            self.startMetrics()
            self.reassertPresentation()
        }
    }

    /// Restore the dedicated panel after wake, display reconfiguration or app activation.
    /// Do not activate the application here: the system retains control of lock/login UI.
    func reassertPresentation() {
        onMain { [self] in
            self.applyDedicatedPresentation()
            self.presentationRetry?.cancel()
            let retry = DispatchWorkItem { [weak self] in self?.applyDedicatedPresentation() }
            self.presentationRetry = retry
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: retry)
        }
    }

    private func applyDedicatedPresentation() {
        #if DESKLINK_RESOURCE_TESTS
        if isResourceTest { return } // Never cover the desktop of whoever runs the tests.
        #endif
        guard !localAccess, !sessionInactive, let window, let screen = DisplayRequest.preferredClientScreen() else { return }
        if NSApp.presentationOptions != DedicatedVideoPresentation.options {
            NSApp.presentationOptions = DedicatedVideoPresentation.options
        }
        NSMenu.setMenuBarVisible(false)
        matchPanelToImage()
        window.setFrame(screen.frame, display: true)
        window.level = DedicatedVideoPresentation.windowLevel
        videoView?.layoutSubtreeIfNeeded()
        videoView?.displayLayer.isHidden = sleeping
        window.makeKeyAndOrderFront(nil)
        DeskLinkLogger.shared.info("Presentation: active=\(NSApp.isActive), policy=\(NSApp.activationPolicy().rawValue), localMenuVisible=\(NSMenu.menuBarVisible()), options=\(NSApp.currentSystemPresentationOptions.rawValue), panel=\(screen.frame), window=\(window.frame), video=\(videoView?.displayLayer.frame ?? .zero).")
        cursor.hide()
        onPresented?()
    }

    /// While the dedicated image is in front, and only then: never under local
    /// access, another user's session or the lock screen, whose text would shrink.
    private func matchPanelToImage() {
        guard let imageSize, window != nil, !localAccess, !sessionInactive, !LocalSession.isScreenLocked else { return }
        panel.show(imageWidth: imageSize.width, imageHeight: imageSize.height)
    }

    @objc func screenLocked() { onMain { self.panel.restore() } }
    @objc private func screenUnlocked() { onMain { self.reassertPresentation() } }

    private func observePresentationChanges() {
        guard appObservers.isEmpty, workspaceObservers.isEmpty else { return }
        // Locking also happens while DeskLink is not the active app.
        for (name, action) in [("com.apple.screenIsLocked", #selector(screenLocked)),
                               ("com.apple.screenIsUnlocked", #selector(screenUnlocked))] {
            DistributedNotificationCenter.default().addObserver(self, selector: action,
                name: Notification.Name(name), object: nil, suspensionBehavior: .deliverImmediately)
        }
        let appCenter = NotificationCenter.default
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didChangeScreenParametersNotification] {
            appObservers.append(appCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.reassertPresentation()
            })
        }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            workspaceObservers.append(workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.resetDisplayedImage()
                self?.reassertPresentation()
            })
        }
        workspaceObservers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.sessionInactive = true
            self.stopScreenClock()
            self.presentationRetry?.cancel()
            self.resetDisplayedImage()
            self.window?.orderOut(nil)
            self.restoreLocalPresentation()
        })
        workspaceObservers.append(workspaceCenter.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.sessionInactive = false
            self?.resetDisplayedImage()
            self?.reassertPresentation()
        })
    }

    private func stopObservingPresentationChanges() {
        appObservers.forEach(NotificationCenter.default.removeObserver)
        workspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        DistributedNotificationCenter.default().removeObserver(self)
        appObservers.removeAll()
        workspaceObservers.removeAll()
        presentationRetry?.cancel()
        presentationRetry = nil
    }

    private func restoreLocalPresentation() {
        cursor.show()
        panel.restore()
        if let previousPresentationOptions { NSApp.presentationOptions = previousPresentationOptions }
        if let previousMenuBarVisible { NSMenu.setMenuBarVisible(previousMenuBarVisible) }
    }

    private func resetDisplayedImage() {
        epochLock.lock()
        imageHidden = sleeping || localAccess || sessionInactive
        epochLock.unlock()
        advanceRenderEpoch()
        videoView?.displayLayer.flushAndRemoveImage()
        metricsRequest = nil
        rendererMeter = VideoRendererMeter()
        previousMetricsTime = nil
    }

    @discardableResult
    private func advanceRenderEpoch() -> UInt64 {
        epochLock.lock()
        defer { epochLock.unlock() }
        renderEpoch &+= 1
        return renderEpoch
    }

    private func currentRenderEpoch() -> UInt64 {
        epochLock.lock()
        defer { epochLock.unlock() }
        return renderEpoch
    }

    private func isImageHidden() -> Bool {
        epochLock.lock()
        defer { epochLock.unlock() }
        return imageHidden
    }

    private func currentConfigurationRevision() -> UInt64 {
        epochLock.lock()
        defer { epochLock.unlock() }
        return configurationRevision
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() }
        else { DispatchQueue.main.async(execute: work) }
    }

    func configure(_ configuration: VideoStreamConfiguration) {
        epochLock.lock()
        if let previous = streamConfiguration, previous.hasSameFormat(as: configuration) {
            // The sender repeats SPS/PPS at every keyframe. Do not clear the
            // image every two seconds when the stream format has not changed.
            epochLock.unlock()
            return
        }
        streamConfiguration = configuration
        configurationRevision &+= 1
        let revision = configurationRevision
        renderEpoch &+= 1
        let epoch = renderEpoch
        epochLock.unlock()
        onMain {
            self.targetRefreshRate = configuration.refreshRate
            self.imageSize = (configuration.pixelWidth, configuration.pixelHeight)
            self.matchPanelToImage()
        }
        renderQueue.async {
            guard revision == self.currentConfigurationRevision() else { return }
            let description = Self.makeFormatDescription(codec: configuration.codec, parameterSets: configuration.parameterSets)
            let halves = configuration.topHeight == nil ? nil : configuration
            self.joiner = halves.flatMap(VideoJoiner.init)
            self.joinerFailures = 0
            self.joinedFormat = nil
            guard let description, halves == nil || self.joiner != nil else {
                self.fail("Invalid video configuration.", epoch: epoch)
                return
            }
            self.halves = halves
            self.formatDescription = description
            self.configuredSize = CGSize(
                width: configuration.pixelWidth,
                height: configuration.pixelHeight
            )
            DispatchQueue.main.async {
                guard epoch == self.currentRenderEpoch() else { return }
                self.videoView?.displayLayer.flushAndRemoveImage()
                self.metricsRequest = nil
                self.rendererMeter = VideoRendererMeter()
                self.previousMetricsTime = nil
            }
        }
    }

    /// `whenDone` is always called once, on a private queue, even for a discarded frame.
    func display(_ frame: VideoFrameMessage, whenDone: (() -> Void)? = nil) {
        let epoch = currentRenderEpoch()
        renderQueue.async {
            defer { whenDone?() }
            guard epoch == self.currentRenderEpoch() else { return }
            if self.decoderEpoch != epoch {
                self.decoderEpoch = epoch
                self.awaitingKeyFrame = true
            }
            // Joining halves costs time even when nobody sees them: a complete frame is
            // requested when the image is shown again, not before.
            guard self.halves == nil || !self.isImageHidden() else { self.awaitingKeyFrame = true; return }
            guard !self.awaitingKeyFrame || frame.isKeyFrame else {
                let now = ProcessInfo.processInfo.systemUptime
                if now - self.lastKeyFrameRequest > 0.5 {
                    self.lastKeyFrameRequest = now
                    self.onNeedsKeyFrame?()
                }
                return
            }
            guard let formatDescription = self.formatDescription else { return }
            let sampleBuffer: CMSampleBuffer?
            if self.halves != nil {
                sampleBuffer = self.joiner?.join(frame.encodedSample, isKeyFrame: frame.isKeyFrame)
                    .flatMap(self.makeSampleBuffer(image:))
                if sampleBuffer == nil, self.restartJoiner() { return }
            } else {
                sampleBuffer = Self.makeSampleBuffer(
                    data: frame.encodedSample,
                    formatDescription: formatDescription,
                    isKeyFrame: frame.isKeyFrame
                )
            }
            guard let sampleBuffer else {
                self.fail("A video frame couldn't be rebuilt.", epoch: epoch)
                return
            }
            self.awaitingKeyFrame = false
            self.joinerFailures = 0

            DispatchQueue.main.async {
                guard epoch == self.currentRenderEpoch(), !self.sleeping,
                      !self.localAccess, !self.sessionInactive,
                      let layer = self.videoView?.displayLayer else { return }
                if layer.status == .failed {
                    layer.flushAndRemoveImage()
                    if !frame.isKeyFrame {
                        self.advanceRenderEpoch()
                        return
                    }
                }
                layer.enqueue(sampleBuffer)
                self.enqueuedFrames += 1
            }
        }
    }

    func stop() {
        epochLock.lock()
        streamConfiguration = nil
        imageHidden = false
        configurationRevision &+= 1
        let revision = configurationRevision
        renderEpoch &+= 1
        epochLock.unlock()
        renderQueue.async {
            guard revision == self.currentConfigurationRevision() else { return }
            self.formatDescription = nil
            self.halves = nil
            self.joiner = nil
            self.joinedFormat = nil
            self.configuredSize = .zero
            self.awaitingKeyFrame = true
        }
        onMain {
            self.stopObservingPresentationChanges()
            self.metricsTimer?.invalidate()
            self.metricsTimer = nil
            self.stopScreenClock()
            self.videoView?.displayLayer.flushAndRemoveImage()
            self.window?.orderOut(nil)
            self.window = nil
            self.videoView = nil
            self.sleeping = false
            self.notice = nil
            self.localAccess = false
            self.sessionInactive = false
            self.restoreLocalPresentation()
            self.previousPresentationOptions = nil
            self.previousMenuBarVisible = nil
            self.rendererMeter = VideoRendererMeter()
            self.metricsRequest = nil
            self.metricsLogCounter = 0
            self.previousMetricsTime = nil
            self.enqueuedFrames = 0
            self.previousEnqueuedFrames = 0
            self.targetRefreshRate = nil
            self.imageSize = nil
            self.senderStatus = ""
        }
    }

    func setSenderStatus(_ text: String) { onMain { self.senderStatus = text } }

    private func startMetrics() {
        metricsTimer?.invalidate()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.checkCursor()
            self?.sampleMetrics()
        }
        metricsTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func checkCursor() {
        guard !localAccess, !sessionInactive, window?.isVisible == true, cursor.reappeared else { return }
        onCursorReappeared?()
    }

    private func sampleMetrics() {
        guard !sleeping, !localAccess, !sessionInactive, metricsRequest == nil,
              let view = videoView, window?.isVisible == true else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if !UserDefaults.standard.bool(forKey: "showVideoDiagnostics") {
            stopScreenClock()
            view.showDiagnostics("", visible: false)
            // Keep aggregate logs, but avoid querying AVFoundation/redrawing a
            // hidden diagnostic overlay every two seconds during normal use.
            if let previousMetricsTime, now - previousMetricsTime < 10 { return }
        }
        let queuedFPS = previousMetricsTime.map { Double(enqueuedFrames - previousEnqueuedFrames) / max(now - $0, 0.001) }
        previousMetricsTime = now
        previousEnqueuedFrames = enqueuedFrames
        let epoch = currentRenderEpoch()
        if #available(macOS 14.4, *) {
            let request = UUID()
            metricsRequest = request
            view.displayLayer.sampleBufferRenderer.loadVideoPerformanceMetrics { [weak self] metrics in
                DispatchQueue.main.async {
                    // An old renderer callback must not clear a new session's request.
                    guard let self, self.metricsRequest == request else { return }
                    self.metricsRequest = nil
                    guard epoch == self.currentRenderEpoch(), !self.sleeping, !self.localAccess,
                          !self.sessionInactive else { return }
                    let measured: String
                    if let metrics {
                        measured = self.rendererMeter.sample(now: ProcessInfo.processInfo.systemUptime,
                            total: metrics.totalNumberOfFrames, dropped: metrics.numberOfDroppedFrames,
                            corrupted: metrics.numberOfCorruptedFrames) ?? "AVFoundation: collecting the first sample…"
                    } else {
                        self.rendererMeter = VideoRendererMeter()
                        measured = "AVFoundation: measurement unavailable (120 fps not confirmed)"
                    }
                    self.publishMetrics(measured, queuedFPS: queuedFPS)
                }
            }
        } else {
            publishMetrics("AVFoundation: measurement requires macOS 14.4 or later", queuedFPS: queuedFPS)
        }
    }

    private func publishMetrics(_ measured: String, queuedFPS: Double?) {
        let visible = UserDefaults.standard.bool(forKey: "showVideoDiagnostics")
        var clockText = "Display clock: not measured"
        if #available(macOS 14.0, *), let view = videoView {
            if visible {
                if screenClock == nil {
                    screenClock = VideoScreenClock(view: view,
                        maximumFPS: DisplayRequest.preferredClientScreen()?.maximumFramesPerSecond ?? 60)
                }
                clockText = (screenClock as? VideoScreenClock)?.sample() ?? "Display clock: unavailable"
            } else { stopScreenClock() }
        }
        let target = targetRefreshRate.map { String(format: "%.0f", $0) } ?? "unknown"
        let queued = queuedFPS.map { String(format: "%.1f", $0) } ?? "—"
        let text = "Target: \(target) fps (not a measurement) | Delivered to renderer: \(queued) fps\n\(clockText)\n\(measured)\nMain Mac: \(senderStatus)"
        if visible { videoView?.showDiagnostics(text, visible: true) }
        onDiagnostics?(text)
        metricsLogCounter += 1
        if !visible || metricsLogCounter % 5 == 0 { DeskLinkLogger.shared.info("Video diagnostics: \(text.replacingOccurrences(of: "\n", with: " | "))") }
    }

    private func stopScreenClock() {
        if #available(macOS 14.0, *) { (screenClock as? VideoScreenClock)?.invalidate() }
        screenClock = nil
    }

    static func makeFormatDescription(codec: String, parameterSets: [Data]) -> CMVideoFormatDescription? {
        let hevc = codec == VideoStreamConfiguration.hevc
        guard hevc || codec == VideoStreamConfiguration.h264 else { return nil }
        // H.264: SPS and PPS. HEVC: VPS, SPS and PPS, in this order.
        let sets = parameterSets.prefix(hevc ? 3 : 2).map { [UInt8]($0) }
        guard sets.count == (hevc ? 3 : 2), sets.allSatisfy({ !$0.isEmpty }) else { return nil }
        let sizes = sets.map(\.count)
        let bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: sizes.reduce(0, +))
        defer { bytes.deallocate() }
        var pointers: [UnsafePointer<UInt8>] = []
        var offset = 0
        for set in sets {
            (bytes + offset).initialize(from: set, count: set.count)
            pointers.append(UnsafePointer(bytes + offset))
            offset += set.count
        }
        var description: CMFormatDescription?
        let status = hevc
            ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault,
                parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &description)
            : CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                parameterSetCount: sets.count, parameterSetPointers: pointers, parameterSetSizes: sizes,
                nalUnitHeaderLength: 4, formatDescriptionOut: &description)
        return status == noErr ? description : nil
    }

    /// macOS may take a decoder away, for example while the display sleeps. A new one
    /// starts at the next complete frame. False after repeated failures: report them.
    private func restartJoiner() -> Bool {
        joinerFailures += 1
        guard joinerFailures <= 3, let halves, let next = VideoJoiner(halves) else { return false }
        DeskLinkLogger.shared.warning("Full-resolution decoder restarted (attempt \(joinerFailures)).")
        joiner = next
        awaitingKeyFrame = true
        return true
    }

    private func makeSampleBuffer(image: CVPixelBuffer) -> CMSampleBuffer? {
        if joinedFormat.map({ CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: image) }) != true {
            joinedFormat = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image,
                                                         formatDescriptionOut: &joinedFormat)
        }
        guard let joinedFormat else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image,
            formatDescription: joinedFormat, sampleTiming: &timing, sampleBufferOut: &sampleBuffer) == noErr,
            let sampleBuffer else { return nil }
        (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) as? [NSMutableDictionary])?
            .first?[kCMSampleAttachmentKey_DisplayImmediately] = true
        return sampleBuffer
    }

    static func makeSampleBuffer(
        data: Data,
        formatDescription: CMVideoFormatDescription,
        isKeyFrame: Bool
    ) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: data.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: data.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let copyStatus = data.withUnsafeBytes { bytes -> OSStatus in
            guard let baseAddress = bytes.baseAddress else {
                return kCMBlockBufferBadLengthParameterErr
            }
            return CMBlockBufferReplaceDataBytes(
                with: baseAddress,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: data.count
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sampleSize = data.count
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: true
        ) as? [NSMutableDictionary] {
            attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
            if !isKeyFrame {
                attachments.first?[kCMSampleAttachmentKey_NotSync] = true
            }
        }
        return sampleBuffer
    }

    private func fail(_ message: String, epoch: UInt64) {
        guard epoch == currentRenderEpoch() else { return }
        DeskLinkLogger.shared.error("Video display: \(message)")
        DispatchQueue.main.async {
            guard epoch == self.currentRenderEpoch() else { return }
            self.onFailure?(message)
        }
    }

    deinit {
        stopScreenClock()
        metricsTimer?.invalidate()
        stopObservingPresentationChanges()
    }
}
