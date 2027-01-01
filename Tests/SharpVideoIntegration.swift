import AppKit
import Network
import VideoToolbox

// Opt-in: creates a real temporary monitor, shows a test pattern only on it, and sends
// it through the production capture, encoder and TLS connection. No input, no Keychain.
enum PairingStore { static let receiverID = "sharp-test-only" }

private final class Pattern: NSView {
    static let colors: [NSColor] = [[1, 0, 0], [0, 1, 0], [0, 0, 1], [0.5, 0.5, 0.5]].map {
        NSColor(srgbRed: $0[0], green: $0[1], blue: $0[2], alpha: 1)
    }
    private let moving = CALayer()

    func begin() {
        wantsLayer = true
        let scale = window!.backingScaleFactor
        func add(_ color: NSColor, _ frame: CGRect) {
            let item = CALayer(); item.backgroundColor = color.cgColor; item.frame = frame; layer!.addSublayer(item)
        }
        add(.black, bounds)
        for (index, color) in Self.colors.enumerated() { add(color, CGRect(x: index * 100, y: 0, width: 100, height: 100)) }
        // Lines of half a point: only a monitor with twice the pixels can draw them.
        for index in 0..<100 { add(.white, CGRect(x: 600 + CGFloat(index) * 2, y: 0, width: 0.5, height: 100)) }
        moving.contentsScale = scale
        moving.backgroundColor = NSColor.white.cgColor
        moving.frame = CGRect(x: 0, y: 300, width: 300, height: 600)
        layer!.addSublayer(moving)
        // Drawn by macOS itself: a display link of a test in the background only runs at 60 Hz.
        let move = CABasicAnimation(keyPath: "position.x")
        move.fromValue = 150; move.toValue = 1890; move.duration = 3.6; move.repeatCount = .infinity
        move.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        moving.add(move, forKey: "move")
    }
}

@main enum SharpVideoIntegration {
    static let suite = "com.desklink.tests.sharp.\(UUID().uuidString)"
    static let manager = VirtualDisplayManager(userDefaults: UserDefaults(suiteName: suite)!)
    static let streamer = VideoStreamer()
    static let keys = [("sharp-test", Data(repeating: 0x47, count: 32))]
    /// `whole`: what an older companion, which cannot join two halves, receives.
    static let whole = CommandLine.arguments.contains("whole")
    static let request = DisplayRequest(pixelWidth: 2048, pixelHeight: 1330, refreshRate: 120, quality: .quality,
                                        sharpWidth: 3024, sharpHeight: 1964, sharpHalves: whole ? nil : true)
    static let joining = DispatchQueue(label: "sharp-test.join", qos: .userInteractive, autoreleaseFrequency: .workItem)
    static var joiner: VideoJoiner?, joined = 0, torn = 0, lost = 0, moved = Set<Int>()
    static var listener: NWListener?, mainMac: PeerConnection?, companion: PeerConnection?, window: NSWindow?
    static var configuration: VideoStreamConfiguration?
    static var keyFrame: Data?
    static var frames = 0, firstFrame = 0.0, lastFrame = 0.0, bytes = 0
    static var worst = 0.0

    static func finish(_ error: String?) -> Never {
        streamer.stop(); mainMac?.cancel(); companion?.cancel(); listener?.cancel(); window?.orderOut(nil)
        manager.destroy()
        UserDefaults.standard.removePersistentDomain(forName: suite)
        if let error { print("FAIL: \(error)"); exit(1) }
        print("PASS: sharp video (\(whole ? "whole image" : "two halves")) crosses capture, HEVC encoder, TLS and decoder on a temporary monitor")
        exit(0)
    }
    static func check(_ value: Bool, _ label: String) {
        guard value else { finish(label) }
        print("PASS: \(label)"); fflush(stdout)
    }

    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        streamer.onFailure = { message in DispatchQueue.main.async { finish(message) } }
        DispatchQueue.main.async {
            manager.create(for: request) { result in
                switch result {
                case .failure(let error): finish(error.localizedDescription)
                case .success(let id): DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { show(id) }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { finish("Test exceeded its deadline") }
        NSApp.run()
    }

    static func show(_ id: CGDirectDisplayID) {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let screen = NSScreen.screens.first(where: { ($0.deviceDescription[key] as? NSNumber)?.uint32Value == id }) else {
            finish("The temporary monitor did not reach AppKit")
        }
        check(screen.frame.size == CGSize(width: 2048, height: 1330) && screen.backingScaleFactor == 2,
              "The desktop has its ordinary size and twice the pixels")
        let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.ignoresMouseEvents = true
        let pattern = Pattern(frame: NSRect(origin: .zero, size: screen.frame.size))
        window.contentView = pattern
        window.setFrame(screen.frame, display: true)
        window.orderFrontRegardless()
        pattern.begin()
        self.window = window
        connect(id)
    }

    static func connect(_ id: CGDirectDisplayID) {
        let parameters = NetworkSupport.tcpParameters(keys: keys)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        guard let listener = try? NWListener(using: parameters) else { finish("No loopback listener") }
        self.listener = listener
        listener.newConnectionHandler = { connection in
            let peer = PeerConnection(acceptedConnection: connection, queue: .main)
            peer.trust() // As after authentication.
            mainMac = peer
            peer.onStateChange = { [weak peer] state in
                guard case .ready = state, let peer else { return }
                streamer.start(displayID: id, request: request, connection: peer, confirmsDelivery: true)
            }
            peer.onFrame = { if $0.kind == .videoReceived { streamer.frameDelivered() } }
            peer.start()
        }
        listener.stateUpdateHandler = { state in
            guard case .ready = state, let port = listener.port else { return }
            let peer = PeerConnection(endpoint: .hostPort(host: "127.0.0.1", port: port),
                                      parameters: NetworkSupport.tcpParameters(keys: keys), callbackQueue: .main)
            companion = peer
            peer.onFrame = { [weak peer] wire in
                receive(wire)
                guard wire.kind == .videoFrame else { return }
                // As the app does: a receipt only when the image is ready to be shown.
                if whole { peer?.send(kind: .videoReceived) } else { join(wire) { peer?.send(kind: .videoReceived) } }
            }
            peer.start()
        }
        listener.start(queue: .main)
    }

    /// Every image is rebuilt, and the edge of the moving block compared above and below the join.
    static func join(_ wire: WireFrame, done: @escaping () -> Void) {
        guard let frame = VideoFrameMessage(data: wire.payload), let top = configuration?.topHeight else { finish("A frame arrived before its description") }
        joining.async {
            defer { done() }
            guard let image = joiner?.join(frame.encodedSample, isKeyFrame: frame.isKeyFrame) else { lost += 1; return }
            CVPixelBufferLockBaseAddress(image, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            let base = CVPixelBufferGetBaseAddressOfPlane(image, 0)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
            func edge(_ y: Int) -> Int { (0..<3024).first { base[y * row + $0] > 128 } ?? -1 }
            let above = edge(top - 12), below = edge(top + 12)
            joined += 1
            if abs(above - below) > 1 { torn += 1 }
            moved.insert(above)
        }
    }

    static func receive(_ wire: WireFrame) {
        if wire.kind == .videoConfiguration,
           let value = try? JSONDecoder.deskLink.decode(VideoStreamConfiguration.self, from: wire.payload) {
            if configuration?.hasSameFormat(as: value) != true { joining.async { joiner = VideoJoiner(value) } }
            configuration = value
        }
        guard wire.kind == .videoFrame, let frame = VideoFrameMessage(data: wire.payload) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        // The first second includes the start of capture.
        if firstFrame == 0 { firstFrame = now + 1 }
        if frame.isKeyFrame { keyFrame = frame.encodedSample }
        guard now >= firstFrame else { return }
        if lastFrame > 0 { worst = max(worst, now - lastFrame) }
        frames += 1; bytes += frame.encodedSample.count; lastFrame = now
        if now - firstFrame >= 4 { conclude(Double(frames) / (now - firstFrame), seconds: now - firstFrame) }
    }

    static func conclude(_ rate: Double, seconds: Double) {
        print(String(format: "Measured: %.1f fps, longest gap %.0f ms, %.0f Mbit/s", rate, worst * 1000, Double(bytes) * 8 / seconds / 1e6))
        check(rate > (whole ? 54 : 108), "About \(whole ? 60 : 120) frames per second arrive while the whole path runs")
        if !whole {
            joining.sync {}
            check(lost == 0 && joined > 400 && moved.count > 100, "The companion rebuilds all of them (\(joined))")
            check(torn == 0, "The moving block is never cut at the join")
        }
        check((configuration?.topHeight == nil) == whole, "The image has the form this companion asked for")
        guard let configuration, let keyFrame else { finish("No complete frame arrived") }
        check(configuration.codec == VideoStreamConfiguration.hevc && configuration.pixelWidth == 3024 && configuration.pixelHeight == 1964,
              "The image has one pixel for each pixel of the panel")
        guard let image = whole ? decodeWhole(keyFrame, configuration) : decodeHalves(keyFrame, configuration) else { finish("The companion cannot decode the image") }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        let base = CVPixelBufferGetBaseAddress(image)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRow(image)
        let scale = 3024.0 / 2048, y = CVPixelBufferGetHeight(image) - Int(50 * scale) // The pattern is at the bottom.
        func color(_ x: Int) -> [Int] { let p = base + y * row + x * 4; return [Int(p[2]), Int(p[1]), Int(p[0])] }
        let seen = (0..<4).map { color(Int((Double($0) * 100 + 50) * scale)) }
        check(zip(seen, [[255, 0, 0], [0, 255, 0], [0, 0, 255], [128, 128, 128]]).allSatisfy { zip($0, $1).allSatisfy { abs($0 - $1) <= 6 } },
              "Colors are the ones drawn on the main Mac \(seen)")
        let lines = (Int(620 * scale)..<Int(780 * scale)).map { color($0)[1] }
        let contrast = lines.max()! - lines.min()!
        check(contrast > 60, "Lines of half a point remain visible (contrast \(contrast) of 255)")
        CVPixelBufferUnlockBaseAddress(image, .readOnly)
        finish(nil)
    }

    static func decodeHalves(_ sample: Data, _ configuration: VideoStreamConfiguration) -> CVPixelBuffer? {
        guard let image = VideoJoiner(configuration)?.join(sample, isKeyFrame: true) else { return nil }
        var result: CVPixelBuffer?, session: VTPixelTransferSession?
        CVPixelBufferCreate(nil, 3024, 1964, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &result)
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
        guard let session, let result, VTPixelTransferSessionTransferImage(session, from: image, to: result) == noErr else { return nil }
        return result
    }

    static func decodeWhole(_ sample: Data, _ configuration: VideoStreamConfiguration) -> CVPixelBuffer? {
        guard let format = VideoDisplayController.makeFormatDescription(codec: configuration.codec, parameterSets: configuration.parameterSets) else { return nil }
        var session: VTDecompressionSession?, block: CMBlockBuffer?, buffer: CMSampleBuffer?, size = sample.count, result: CVPixelBuffer?
        VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &session)
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: size, flags: 0, blockBufferOut: &block)
        guard let session, let block else { return nil }
        _ = sample.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: size) }
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &buffer)
        guard let buffer else { return nil }
        VTDecompressionSessionDecodeFrame(session, sampleBuffer: buffer, flags: [], infoFlagsOut: nil) { _, _, image, _, _ in result = image }
        return result
    }
}
