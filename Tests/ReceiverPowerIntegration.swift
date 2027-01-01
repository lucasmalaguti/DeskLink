import AppKit
import CoreGraphics
import Foundation
import Network

// Production ReceiverController + PeerConnection + TLS/framing, with inert OS
// boundaries. Never captures screens, creates displays, posts HID or changes power.
enum AppConstants {
    /// Below the ports which macOS gives to outgoing connections, and another one in each process.
    static let defaultPort = NWEndpoint.Port(rawValue: UInt16(20_000 + getpid() % 25_000))!
    static let protocolVersion = 7
    static let bonjourType = "_desklinktest._tcp"
    static let maximumFrameSize = 16 * 1_024 * 1_024
}
enum PairingStore {
    static let receiverID = "integration-only"
    static let secret = Data(repeating: 0x73, count: 32)
    static func receiverSecret() throws -> Data { secret }
    static func forgetClients() {}
}
enum WakeOnLAN { static func hardwareAddresses() -> [String] { [] } }
final class DeskLinkLogger {
    static let shared = DeskLinkLogger()
    func info(_ message: String) {}
    func warning(_ message: String) { print("TEST: \(message)") }
    func error(_ message: String) { print("TEST receiver error: \(message)") }
}
final class MicrophoneReceiver {
    static func deviceName() -> String? { nil }
    var onStatus: ((MicrophoneStatus) -> Void)?
    func start() { onStatus?(MicrophoneStatus(available: true, message: "Test microphone")) }
    func stop() {}
    func receive(_ data: Data) {}
    func setMuted(_ muted: Bool) {}
}
final class CameraReceiver {
    static weak var current: CameraReceiver?
    init() { Self.current = self }
    var onStatus: ((CameraStatus) -> Void)?
    var offered = false, images = 0
    func setOffered(_ offered: Bool) { self.offered = offered }
    func stop() { offered = false }
    func recheck() {}
    func receive(_ data: Data, done: @escaping () -> Void) { images += 1; done() }
}
final class SessionPower {
    static weak var current: SessionPower?
    var onChange: ((RemotePowerState) -> Void)?
    var state = RemotePowerState.awake
    var activityCount = 0
    init() { Self.current = self }
    func observe() {}
    func endSession() {}
    func userActivity(force: Bool = false) { activityCount += 1 }
    func emit(_ state: RemotePowerState) { self.state = state; onChange?(state) }
}
final class EventInjector {
    static var injected = 0
    func releaseAll() {}
    func recoverCursor(force: Bool = false) {}
    func post(flattenedEvent: Data) { Self.injected += 1 }
    func post(pointerMove: PointerMoveMessage) { Self.injected += 1 }
    func post(scroll: ScrollMessage) { Self.injected += 1 }
}
final class VirtualDisplayManager {
    static var created = 0
    static var removed = 0
    static var failNext = false
    static var failSharp = false
    static var requests: [DisplayRequest] = []
    private var exists = false
    func create(for request: DisplayRequest, completion: @escaping (Result<CGDirectDisplayID, Error>) -> Void) {
        Self.requests.append(request)
        if Self.failNext || (Self.failSharp && request.isSharp) {
            Self.failNext = false
            completion(.failure(NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Simulated display refusal"])))
            return
        }
        exists = true; Self.created += 1
        completion(.success(1_000))
    }
    func destroy() { if exists { Self.removed += 1 }; exists = false }
}
final class VideoStreamer {
    static weak var current: VideoStreamer?
    var onStatus: ((String) -> Void)?
    var onFailure: ((String) -> Void)?
    var starts = 0
    var stops = 0
    var failuresRemaining = 0
    init() { Self.current = self }
    var confirmsDelivery: Bool?
    var request: DisplayRequest?
    var delivered = 0
    var keyFrameRequests = 0
    func frameDelivered() { delivered += 1 }
    func requestKeyFrame() { keyFrameRequests += 1 }
    func start(displayID: CGDirectDisplayID, request: DisplayRequest, connection: PeerConnection, confirmsDelivery: Bool) {
        starts += 1
        self.request = request
        self.confirmsDelivery = confirmsDelivery
        if failuresRemaining > 0 { failuresRemaining -= 1; onFailure?("Simulated displays not ready after wake") }
        else { onStatus?("Video on (simulated capture).") }
    }
    func stop() { stops += 1 }
}

@main
enum ReceiverPowerIntegration {
    static var receiver: ReceiverController!
    static var client: PeerConnection!
    static var acknowledgements = 0
    static var powerMessages: [RemotePowerState] = []
    static var checks = 0
    static var lastAck: HelloAcknowledgement?
    static var kinds: [WireKind] = []

    static func main() {
        _ = NSApplication.shared
        Task { @MainActor in await run() }
        NSApp.run()
    }

    @MainActor static func check(_ condition: Bool, _ message: String) {
        if !condition {
            fputs("FAIL: \(message)\n", stderr)
            client?.cancel(); receiver?.shutdown(); exit(1)
        }
        checks += 1; print("PASS: \(message)"); fflush(stdout)
    }

    @MainActor static func until(_ message: String, seconds: Double = 5, _ predicate: () -> Bool) async {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while !predicate(), ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        check(predicate(), message)
    }

    @MainActor static func run() async {
        await runRelaunchChecks()
        receiver = ReceiverController(reservationDuration: 3, defaults: defaults)
        var choices: [Bool] = []
        receiver.onRunChoice = { choices.append($0) }
        receiver.start()
        await until("Test receiver listens on an isolated port") { receiver.status == .listening }
        let interrupted = NWError.dns(-65563)
        let originalCode = receiver.pairingCode
        let discovery = ReceiverDiscovery()
        discovery.start()
        receiver.handleListenerFailure(interrupted)
        discovery.handleBrowserFailure(interrupted)
        check(receiver.status == .starting && discovery.errorMessage != nil, "ServiceNotRunning starts recovery for listener and browser")
        receiver.start()
        discovery.start()
        check(receiver.pairingCode == originalCode && receiver.status == .starting, "Repeated start cannot replace a pending recovery or regenerate the code")
        await until("Listener and browser return without manual intervention") {
            receiver.status == .listening && discovery.errorMessage == nil
        }
        check(receiver.pairingCode == originalCode, "Automatic recovery preserves the original pairing code")
        await runPairingChecks(interrupted: interrupted)
        VirtualDisplayManager.failNext = true
        openRecoveryClient(id: "any-notebook", token: nil)
        await until("A refused display is reported to the client") { lastAck != nil }
        check(lastAck?.accepted == false && lastAck?.retryable != true && lastAck?.waking == nil,
              "Display failure with no recent wake stays final instead of retrying forever")
        client.cancel()
        VirtualDisplayManager.requests = []
        openRecoveryClient(id: "same-notebook", token: nil, sharp: true)
        await until("A sharp image is accepted") { lastAck?.accepted == true && receiver.isActive }
        check(VirtualDisplayManager.requests.map(\.isSharp) == [true] && VideoStreamer.current?.request?.isSharp == true && VideoStreamer.current?.request?.videoWidth == 3024,
              "Monitor and capture both use the panel's pixels")
        client.sendAndFinish(kind: .goodbye)
        await until("Sharp session ends normally") { receiver.status == .listening }
        client.cancel()
        VirtualDisplayManager.failSharp = true; VirtualDisplayManager.requests = []
        openRecoveryClient(id: "same-notebook", token: nil, sharp: true)
        await until("A main Mac without a high-density monitor still accepts the session") { lastAck?.accepted == true && receiver.isActive }
        check(VirtualDisplayManager.requests.map(\.isSharp) == [true, false] && VideoStreamer.current?.request?.isSharp == false && VideoStreamer.current?.request?.videoWidth == 2048,
              "It falls back once to the ordinary monitor and image")
        client.sendAndFinish(kind: .goodbye)
        await until("Fallback session ends normally") { receiver.status == .listening }
        client.cancel()
        VirtualDisplayManager.failSharp = false
        let power = SessionPower.current!
        // Screens which are still turning on: macOS refuses the monitor and only then says that they are on.
        power.state = .displaysAsleep
        VirtualDisplayManager.failNext = true
        openRecoveryClient(id: "same-notebook", token: nil)
        await until("A refusal with the screens off is answered") { lastAck != nil }
        check(lastAck?.accepted == false && lastAck?.retryable == true && lastAck?.waking == nil && power.activityCount == 0,
              "Automatic reconnection may try again, but nobody is told that the main Mac is waking")
        client.cancel()
        VirtualDisplayManager.failNext = true; VirtualDisplayManager.requests = []
        openRecoveryClient(id: "same-notebook", token: nil, wake: true, sharp: true)
        await until("A refusal before the screens are on is answered") { lastAck != nil }
        check(lastAck?.accepted == false && lastAck?.retryable == true && lastAck?.waking == true && power.activityCount == 1,
              "The user's request is retried by the companion instead of ending in an error")
        check(VirtualDisplayManager.requests.map(\.isSharp) == [true], "without giving up the sharp image")
        client.cancel()
        power.emit(.awake)
        openRecoveryClient(id: "same-notebook", token: nil, wake: true, sharp: true)
        await until("The next attempt connects") { lastAck?.accepted == true && receiver.isActive }
        check(VideoStreamer.current?.request?.isSharp == true, "with the sharp image")
        client.sendAndFinish(kind: .goodbye)
        await until("That session ends normally") { receiver.status == .listening }
        client.cancel()
        power.activityCount = 0
        VirtualDisplayManager.created = 0; VirtualDisplayManager.removed = 0
        VideoStreamer.current?.starts = 0; VideoStreamer.current?.stops = 0
        client = PeerConnection(endpoint: .hostPort(host: "127.0.0.1", port: AppConstants.defaultPort),
            parameters: NetworkSupport.tcpParameters(keys: [("trusted", PairingStore.secret)]), callbackQueue: .main)
        client.onStateChange = { state in
            if case .ready = state {
                let hello = HelloMessage(protocolVersion: AppConstants.protocolVersion, deviceName: "Integration client",
                    displayRequest: DisplayRequest(pixelWidth: 2048, pixelHeight: 1280, refreshRate: 60, quality: .quality),
                    trustedSecret: PairingStore.secret)
                client.send(kind: .hello, payload: try! JSONEncoder.deskLink.encode(hello))
            }
        }
        client.onFrame = { frame in
            kinds.append(frame.kind)
            if frame.kind == .helloAcknowledgement,
               let ack = try? JSONDecoder.deskLink.decode(HelloAcknowledgement.self, from: frame.payload), ack.accepted {
                acknowledgements += 1
                client.enableHeartbeat()
            }
            if frame.kind == .powerState, let text = String(data: frame.payload, encoding: .utf8),
               let state = RemotePowerState(rawValue: text) { powerMessages.append(state) }
        }
        client.start()
        await until("Production pairing activates the receiver") { acknowledgements == 1 && receiver.isActive }
        let video = VideoStreamer.current!
        check(video.starts == 1 && VirtualDisplayManager.created == 1, "Capture starts once after pairing")
        let camera = CameraReceiver.current!
        camera.onStatus?(CameraStatus(wanted: true, message: "Test camera"))
        try? await Task.sleep(nanoseconds: 200_000_000)
        check(!kinds.contains(.cameraStatus) && receiver.cameraMessage == "Test camera", "An older companion never receives camera messages")
        receiver.send(UpdateMessage(step: .prepare, version: "0.9.1"))
        try? await Task.sleep(nanoseconds: 200_000_000)
        check(receiver.otherVersion == nil && !kinds.contains(.update), "nor requests to update, which it wouldn't understand")
        check(video.confirmsDelivery == false, "A client which does not confirm frames is never waited for")
        receiver.handleListenerFailure(interrupted)
        check(receiver.isActive && video.stops == 0, "Bonjour failure does not interrupt an authenticated session")
        power.emit(.displaysAsleep)
        await until("Display-sleep state reaches the client through real TLS") { powerMessages.last == .displaysAsleep }
        check(video.stops == 1 && VirtualDisplayManager.removed == 0, "Display sleep suspends capture without removing the monitor")
        let move = PointerMoveMessage(eventType: CGEventType.mouseMoved.rawValue, deltaX: 8, deltaY: 2, flags: 0, button: 0)
        client.send(kind: .pointerMove, payload: move.encoded)
        client.send(kind: .wake)
        await until("Explicit wake reaches the power layer") { power.activityCount == 1 }
        check(EventInjector.injected == 0, "Input in flight during sleep cannot wake or inject a click/movement")
        video.failuresRemaining = 2
        power.emit(.awake)
        await until("Wake recovers from two unavailable-display capture failures", seconds: 6) { video.starts == 4 }
        check(acknowledgements == 1 && VirtualDisplayManager.created == 1, "Wake recovery needs neither re-pairing nor a new monitor")
        power.emit(.systemAsleep)
        await until("Full system sleep is sent to the client") { powerMessages.last == .systemAsleep }
        check(video.stops == 2, "Full system sleep also suspends capture")
        video.failuresRemaining = 20
        power.emit(.awake)
        await until("Recovery makes three bounded retries", seconds: 8) { video.starts == 8 }
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        check(video.starts == 8, "Persistent capture failure cannot create an infinite restart loop")
        power.emit(.displaysAsleep)
        power.emit(.awake) // A new sleep/wake cycle resets the retry budget.
        await until("New wake cycle starts capture again") { video.starts == 9 }
        receiver.handleListenerFailure(interrupted)
        client.sendAndFinish(kind: .goodbye)
        await until("Disconnect during listener recovery keeps automatic retry armed") { receiver.status == .starting }
        await until("Goodbye releases the authenticated session") { receiver.status == .listening }
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        check(video.starts == 9 && VirtualDisplayManager.removed == 1, "Disconnect cancels pending recovery and removes the monitor exactly once")
        video.failuresRemaining = 0
        client.cancel()
        openRecoveryClient(id: "same-notebook", token: nil, videoReceipts: true, camera: true, appVersion: "0.9.0")
        await until("Recovery-capable client is authenticated") { lastAck?.accepted == true && receiver.isActive }
        var asked: [UpdateMessage] = []
        receiver.onUpdateMessage = { asked.append($0) }
        let update = UpdateMessage(step: .prepare, version: "0.9.1")
        check(lastAck?.appVersion == "0.9.0" && receiver.otherVersion == AppVersion("0.9.0"), "Both sides tell their version")
        receiver.send(update)
        await until("A request to update reaches the companion") { kinds.contains(.update) }
        client.send(kind: .update, payload: Data("{}".utf8))
        client.send(kind: .update, payload: try! JSONEncoder.deskLink.encode(update))
        await until("and one of its own reaches the main Mac") { !asked.isEmpty }
        check(asked == [update], "An unreadable request is ignored")
        let offer = try! JSONEncoder.deskLink.encode(CameraOffer(available: true))
        check(lastAck?.camera == true && !camera.offered, "The main Mac announces the camera and waits for the companion's offer")
        client.send(kind: .cameraOffer, payload: offer)
        await until("The offer reaches the virtual camera") { camera.offered }
        camera.onStatus?(CameraStatus(wanted: true, message: "In use"))
        await until("The request reaches the companion") { kinds.contains(.cameraStatus) }
        for _ in 0..<3 { client.send(kind: .cameraFrame, payload: Data([1, 0, 5])) }
        await until("Every camera image is confirmed") { camera.images == 3 && kinds.filter { $0 == .cameraReceived }.count == 3 }
        client.send(kind: .cameraOffer, payload: Data("?".utf8))
        await until("An unreadable offer counts as none") { !camera.offered }
        client.send(kind: .cameraOffer, payload: offer)
        await until("Offered before sleep") { camera.offered }
        power.emit(.displaysAsleep)
        check(!camera.offered, "Sleep of the main Mac closes the camera at once")
        client.send(kind: .cameraOffer, payload: offer); client.send(kind: .wake)
        try? await Task.sleep(nanoseconds: 300_000_000)
        check(!camera.offered, "An offer during sleep is ignored")
        power.activityCount -= 1 // Only a marker in this test.
        power.emit(.awake)
        client.send(kind: .cameraOffer, payload: offer)
        await until("Offered again after waking") { camera.offered }
        check(video.confirmsDelivery == true && lastAck?.videoReceipts == true, "Both sides agree to confirm video frames")
        client.send(kind: .videoReceived)
        client.send(kind: .videoKeyFrameRequest)
        await until("Receipts and complete-frame requests reach the video") { video.delivered == 1 && video.keyFrameRequests == 1 }
        video.confirmsDelivery = nil
        power.emit(.displaysAsleep); power.emit(.awake)
        await until("Video restarted after sleep still uses receipts") { video.confirmsDelivery == true }
        receiver.restartAdvertising()
        check(receiver.isActive, "A network option cannot interrupt an active session")
        let token = lastAck!.resumeToken!
        let created = VirtualDisplayManager.created
        let removed = VirtualDisplayManager.removed
        client.cancel() // Unexpected cable/transport loss, no Goodbye.
        await until("Unexpected loss releases the session for recovery") { receiver.status == .listening }
        check(!camera.offered, "The end of the session closes the camera")
        check(receiver.otherVersion == nil, "and forgets the version of the other Mac")
        check(VirtualDisplayManager.removed == removed, "Short network loss retains the virtual monitor")
        openRecoveryClient(id: "different-notebook", token: token)
        await until("A different client cannot use the reserved session") { lastAck?.accepted == false }
        check(lastAck?.retryable == true && VirtualDisplayManager.created == created,
              "Reserved session rejects another client without creating a second display")
        client.cancel()
        openRecoveryClient(id: "same-notebook", token: token)
        await until("Same client resumes with its session token") { lastAck?.accepted == true && receiver.isActive }
        check(VirtualDisplayManager.created == created && VirtualDisplayManager.removed == removed,
              "Authenticated resume reuses the same monitor rather than rearranging windows")
        check(lastAck?.resumeToken != token, "Resuming rotates the session token")
        client.cancel() // The notebook's app was closed or crashed; its token is gone.
        await until("Session is reserved again") { receiver.status == .listening }
        openRecoveryClient(id: "different-notebook", token: nil)
        await until("Another Mac without a token still waits") { lastAck?.accepted == false && lastAck?.retryable == true }
        client.cancel()
        openRecoveryClient(id: "same-notebook", token: token)
        await until("An outdated token still waits") { lastAck?.accepted == false && lastAck?.retryable == true }
        client.cancel()
        openRecoveryClient(id: "same-notebook", token: nil)
        await until("The same notebook returns at once after its app is reopened") { lastAck?.accepted == true && receiver.isActive }
        check(VirtualDisplayManager.created == created && VirtualDisplayManager.removed == removed,
              "Reopening the app keeps the same monitor and window arrangement")
        client.cancel()
        await until("Unrecovered reservation expires and releases its monitor", seconds: 5) {
            receiver.status == .listening && VirtualDisplayManager.removed == removed + 1
        }
        client.cancel()
        let beforeSleep = VirtualDisplayManager.created
        power.state = .systemAsleep // Dark wake: network is up, no session is active.
        openRecoveryClient(id: "same-notebook", token: nil)
        await until("Connection during system sleep is answered") { lastAck != nil }
        check(lastAck?.accepted == false && lastAck?.retryable == true && VirtualDisplayManager.created == beforeSleep,
              "System sleep refuses a new session, retryable, without creating a display")
        check(receiver.status == .listening && power.activityCount == 1 && lastAck?.waking == nil,
              "Automatic reconnection keeps the receiver available and does not wake the main Mac")
        client.cancel()
        openRecoveryClient(id: "same-notebook", token: nil, wake: true, secret: Data(repeating: 1, count: 32))
        await until("Wrong code during sleep is answered") { lastAck != nil }
        check(lastAck?.accepted == false && lastAck?.retryable != true && power.activityCount == 1,
              "An unauthenticated request can never wake the main Mac")
        client.cancel()
        openRecoveryClient(id: "same-notebook", token: nil, wake: true)
        await until("Requested wake is answered") { lastAck != nil }
        check(power.activityCount == 2 && lastAck?.accepted == false && lastAck?.retryable == true && lastAck?.waking == true,
              "A user's request during a dark wake declares activity and asks the client to retry")
        check(VirtualDisplayManager.created == beforeSleep, "No display is created until the main Mac is fully awake")
        client.cancel()
        // Screens still off: over the cable this would already be accepted.
        power.state = .displaysAsleep
        openRecoveryClient(id: "same-notebook", token: nil, wake: true, insteadOfCable: true)
        await until("Wi-Fi in place of the cable is answered while waking") { lastAck != nil }
        check(lastAck?.accepted == false && lastAck?.retryable == true && lastAck?.waking == true && power.activityCount == 3
              && VirtualDisplayManager.created == beforeSleep, "The main Mac wakes but gives its cable time to come back")
        client.cancel()
        power.activityCount = 2
        power.emit(.awake)
        VirtualDisplayManager.failNext = true
        openRecoveryClient(id: "same-notebook", token: nil, wake: true)
        await until("Display failure right after waking is answered") { lastAck != nil }
        check(lastAck?.accepted == false && lastAck?.retryable == true && lastAck?.waking == true && power.activityCount == 2,
              "Display services lagging behind a wake are retried; an awake main Mac needs no activity")
        client.cancel()
        openRecoveryClient(id: "same-notebook", token: nil, wake: true)
        await until("Same client connects once the main Mac is awake") { lastAck?.accepted == true && receiver.isActive }
        check(VirtualDisplayManager.created == beforeSleep + 1, "Awake connection creates exactly one display")
        let reservedToken = lastAck!.resumeToken!
        client.cancel()
        await until("Lost session is reserved before sleep") { receiver.status == .listening }
        power.state = .systemAsleep
        openRecoveryClient(id: "different-notebook", token: nil, wake: true)
        await until("Another client is answered during the reservation") { lastAck != nil }
        check(lastAck?.accepted == false && power.activityCount == 2, "A client which would be refused anyway cannot wake the main Mac")
        client.cancel()
        openRecoveryClient(id: "same-notebook", token: reservedToken, wake: true)
        await until("Reserved session still resumes during sleep") { lastAck?.accepted == true && receiver.isActive }
        check(power.activityCount == 3, "Resuming at the user's request also completes the wake")
        check(VirtualDisplayManager.created == beforeSleep + 1, "Resuming during sleep reuses the existing display")
        client.sendAndFinish(kind: .goodbye)
        await until("Resumed session ends normally") { receiver.status == .listening }
        client.cancel()
        power.state = .displaysAsleep // Only the panels are off: the client must still be able to connect and wake them.
        openRecoveryClient(id: "same-notebook", token: nil, wake: true)
        await until("Display-only sleep still accepts connections") { lastAck?.accepted == true && receiver.isActive }
        check(power.activityCount == 4, "Connecting on request lights the sleeping screens")
        client.sendAndFinish(kind: .goodbye)
        await until("Display-sleep session ends normally") { receiver.status == .listening }
        client.cancel()
        power.state = .awake
        let codeBefore = receiver.pairingCode
        receiver.restartAdvertising()
        check(receiver.status == .starting, "Changing a network option announces the receiver again")
        await until("Receiver returns with the new option and the same code") { receiver.status == .listening && receiver.pairingCode == codeBefore }
        receiver.handleListenerFailure(interrupted)
        discovery.handleBrowserFailure(interrupted)
        receiver.stop()
        discovery.stop()
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        check(receiver.status == .stopped && receiver.pairingCode == "------" && discovery.errorMessage == nil,
              "Explicit stop cancels pending recovery")
        check(choices == [true, false], "Only start and stop are remembered for the next launch, not failures or repeated starts")
        receiver.start()
        await until("Manual start works after stopping a pending retry") { receiver.status == .listening }
        receiver.handleListenerFailure(.posix(.EADDRINUSE))
        check(receiver.status == .error, "Port conflicts remain visible instead of retrying forever")
        receiver.start()
        await until("Receiver can be restarted after a permanent failure") { receiver.status == .listening }
        receiver.handleListenerFailure(interrupted)
        receiver.shutdown(); client.cancel()
        defaults.removePersistentDomain(forName: suite)
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        check(receiver.status != .listening, "Shutdown cancels the pending receiver restart")
        check(choices.last == true, "Quitting is not remembered as stopping the receiver")
        print("PASS: \(checks) receiver lifecycle checks; real loopback TLS, simulated display/capture/power/input.")
        exit(0)
    }

    /// Someone on the network who knows what everyone knows: the port and the pairing transport.
    final class Stranger {
        let peer = PeerConnection(endpoint: .hostPort(host: "127.0.0.1", port: AppConstants.defaultPort),
            parameters: NetworkSupport.tcpParameters(keys: [("pairing", Pairing.transportKey)]), callbackQueue: .main)
        var kinds: [WireKind] = [], refusal: Pairing.Refusal?, key: Data?
        var ready = false, closed = false
        var holdsConfirmation = false
        private var pairing: Pairing.Companion?
        private var confirmation: Data?

        init() {
            peer.onStateChange = { [weak self] state in
                switch state {
                case .ready: self?.ready = true
                case .failed, .cancelled: self?.closed = true
                default: break
                }
            }
            peer.onFrame = { [weak self] frame in
                guard let self else { return }
                self.kinds.append(frame.kind)
                switch frame.kind {
                case .pairingReply:
                    let reply = try! JSONDecoder.deskLink.decode(Pairing.Reply.self, from: frame.payload)
                    self.confirmation = try! JSONEncoder.deskLink.encode(self.pairing!.confirm(reply))
                    if !self.holdsConfirmation { self.confirm() }
                case .pairingResult:
                    self.key = try? self.pairing!.finish(JSONDecoder.deskLink.decode(Pairing.Result.self, from: frame.payload)).key
                case .pairingRefused:
                    self.refusal = Pairing.Refusal(rawValue: String(decoding: frame.payload, as: UTF8.self))
                default: break
                }
            }
            peer.start()
        }
        func pair(_ code: String, version: Int = AppConstants.protocolVersion) {
            pairing = try! Pairing.Companion(code: code, id: "stranger")
            var start = pairing!.start
            start.protocolVersion = version
            peer.send(kind: .pairingStart, payload: try! JSONEncoder.deskLink.encode(start))
        }
        func confirm() { peer.send(kind: .pairingConfirmation, payload: confirmation!) }
    }

    @MainActor static func stranger(_ what: String, _ work: (Stranger) -> Void, until done: @escaping (Stranger) -> Bool = { $0.closed }) async -> Stranger {
        let stranger = Stranger()
        await until("\(what): connects") { stranger.ready }
        work(stranger)
        await until("\(what): is answered") { done(stranger) }
        return stranger
    }

    static let suite = "com.desklink.tests.receiver-pairing.\(UUID().uuidString)"
    static let defaults = UserDefaults(suiteName: suite)!

    @MainActor static func runRelaunchChecks() async {
        func launch(automatically: Bool) async {
            receiver = ReceiverController(defaults: defaults)
            receiver.start(automatically: automatically)
            await until("The main Mac listens after a launch") { receiver.status == .listening }
        }
        func guess(_ times: Int) async {
            for _ in 0..<times {
                let code = String(format: "%06d", (Int(receiver.pairingCode)! + 1) % 1_000_000)
                _ = await stranger("Guess", { $0.pair(code) })
            }
        }
        await launch(automatically: true)
        check(!receiver.pairingPaused && Int(receiver.pairingCode) != nil, "An ordinary launch shows a code")
        await guess(3)
        receiver.shutdown()
        await launch(automatically: true)
        await guess(1)
        check(!receiver.pairingPaused, "Wrong codes before a restart still count")
        await guess(1)
        check(receiver.pairingPaused, "so that restarts don't add guesses")
        receiver.shutdown()
        await launch(automatically: true)
        let guest = await stranger("After a restart", { $0.pair("000000") })
        check(receiver.pairingPaused && receiver.pairingCode == "------" && guest.refusal == .paused, "A restart by itself doesn't allow pairing again")
        receiver.stop()
        receiver.start()
        check(!receiver.pairingPaused && Int(receiver.pairingCode) != nil, "Someone who turns it on does")
        await until("It listens again") { receiver.status == .listening }
        receiver.shutdown()
    }

    @MainActor static func runPairingChecks(interrupted: NWError) async {
        func wrong(_ code: String) -> String { String(format: "%06d", (Int(code)! + 1) % 1_000_000) }
        let first = receiver.pairingCode
        check(first.count == 6 && Int(first) != nil && !receiver.pairingPaused, "The main Mac shows six digits")
        let paired = await stranger("Right code", { $0.pair(first) })
        check(paired.key == PairingStore.secret && paired.kinds == [.pairingReply, .pairingResult], "The right code brings the key of the sessions")
        check(receiver.pairingCode != first && Int(receiver.pairingCode) != nil, "and is replaced, because it was used")
        check(receiver.status == .listening && VirtualDisplayManager.created == 0, "Pairing alone starts no session and creates no display")
        let reused = await stranger("Used code", { $0.pair(first) })
        check(reused.key == nil && reused.refusal == .wrongCode && reused.kinds == [.pairingReply, .pairingRefused],
              "A used code is refused, and the refusal proves nothing to whoever guessed")

        let shared = receiver.pairingCode
        let slow = await stranger("Two at once", { $0.holdsConfirmation = true; $0.pair(shared) }, until: { $0.kinds == [.pairingReply] })
        let fast = await stranger("The faster one", { $0.pair(shared) })
        slow.confirm()
        await until("The slower one is answered") { slow.closed }
        check(fast.key == PairingStore.secret && slow.key == nil && slow.refusal == .wrongCode, "A code pairs one companion, even with two at the same time")

        let old = await stranger("Another version", { $0.pair(receiver.pairingCode, version: 6) })
        check(old.refusal == .incompatible, "Another version is told to update")
        let hello = HelloMessage(protocolVersion: AppConstants.protocolVersion, deviceName: "Stranger",
            displayRequest: DisplayRequest(pixelWidth: 2048, pixelHeight: 1280, refreshRate: 60, quality: .quality), wake: true)
        let uninvited = await stranger("No key", { $0.peer.send(kind: .hello, payload: try! JSONEncoder.deskLink.encode(hello)) })
        check(uninvited.kinds == [.helloAcknowledgement] && VirtualDisplayManager.requests.isEmpty && SessionPower.current!.activityCount == 0,
              "Without the key there is no session, display or wake")
        EventInjector.injected = 0
        let typist = await stranger("Input without a session", {
            $0.peer.send(kind: .pointerMove, payload: PointerMoveMessage(eventType: 5, deltaX: 1, deltaY: 1, flags: 0, button: 0).encoded) })
        check(typist.kinds == [.error] && EventInjector.injected == 0, "Input is never accepted before a session")
        var asked = 0
        receiver.onUpdateMessage = { _ in asked += 1 }
        let updater = await stranger("Update without a session", {
            $0.peer.send(kind: .update, payload: try! JSONEncoder.deskLink.encode(UpdateMessage(step: .prepare, version: "9.9.9"))) })
        check(updater.kinds == [.error] && asked == 0, "Nobody outside a session can ask for an update")
        // Valid, and answered if it were small.
        let padded = HelloMessage(protocolVersion: AppConstants.protocolVersion, deviceName: String(repeating: "x", count: 20_000), displayRequest: hello.displayRequest)
        let large = await stranger("Large message", { $0.peer.send(kind: .hello, payload: try! JSONEncoder.deskLink.encode(padded)) })
        let announced = await stranger("Garbage", { $0.peer.send(kind: .pairingStart, payload: Data("{}".utf8)) })
        let hasty = await stranger("Confirmation first", { $0.peer.send(kind: .pairingConfirmation, payload: Data(#"{"tag":""}"#.utf8)) })
        let twice = await stranger("Two starts", { $0.holdsConfirmation = true; $0.pair("000000"); $0.pair("000001") })
        check([large, announced, hasty].allSatisfy { $0.kinds.isEmpty } && twice.kinds.count <= 1 && twice.key == nil, "Messages which are large, invalid or out of place end the connection")
        check(receiver.status == .listening && !receiver.pairingPaused, "and nothing else")
        receiver.renewPairingCode()
        let insistent = await stranger("Many tries at once", { stranger in
            for _ in 0..<20 {
                stranger.pair(wrong(receiver.pairingCode))
                stranger.peer.send(kind: .pairingConfirmation, payload: Data(#"{"tag":""}"#.utf8))
            }
        })
        check(insistent.kinds.filter { $0 == .pairingReply }.count <= 1 && defaults.integer(forKey: "wrongPairingCodes") == 1, "A connection has one try, however much it sends")

        receiver.renewPairingCode()
        for attempt in 1...ReceiverController.maximumWrongCodes {
            let guess = await stranger("Guess \(attempt)", { $0.pair(wrong(receiver.pairingPaused ? "0" : receiver.pairingCode)) })
            check(guess.key == nil && guess.refusal == (attempt < ReceiverController.maximumWrongCodes ? .wrongCode : .paused), "Guess \(attempt) is refused")
        }
        check(receiver.pairingPaused && receiver.pairingCode == "------" && receiver.status == .listening, "Too many wrong codes pause pairing and remove the code")
        let blank = await stranger("No code", { $0.pair("------") })
        check(blank.refusal == .paused && blank.kinds == [.pairingRefused], "While paused, nothing is even tried")
        receiver.handleListenerFailure(interrupted)
        await until("The listener returns from a failure") { receiver.status == .listening }
        check(receiver.pairingPaused, "A network failure doesn't allow more guesses")
        openRecoveryClient(id: "same-notebook", token: nil)
        await until("A paired companion still connects while pairing is paused") { lastAck?.accepted == true && receiver.isActive }
        receiver.renewPairingCode()
        let meanwhile = await stranger("During a session", { $0.pair(receiver.pairingCode) })
        check(meanwhile.refusal == .busy && receiver.isActive, "Nobody pairs during a session, which continues")
        let images = CameraReceiver.current!.images
        client.send(kind: .cameraFrame, payload: Data(count: 200_000))
        await until("After authentication, large messages pass") { CameraReceiver.current!.images == images + 1 }
        client.sendAndFinish(kind: .goodbye)
        await until("That session ends") { receiver.status == .listening }
        let again = await stranger("New code", { $0.pair(receiver.pairingCode) })
        check(again.key == PairingStore.secret, "A new code, asked for at the main Mac, allows pairing again")
        VirtualDisplayManager.created = 0; VirtualDisplayManager.removed = 0; VirtualDisplayManager.requests = []
        SessionPower.current!.activityCount = 0; EventInjector.injected = 0
        CameraReceiver.current!.images = 0
    }

    @MainActor static func openRecoveryClient(id: String, token: String?, wake: Bool? = nil, secret: Data? = PairingStore.secret,
                                              videoReceipts: Bool? = nil, sharp: Bool = false, camera: Bool? = nil, insteadOfCable: Bool? = nil, appVersion: String? = nil) {
        lastAck = nil; kinds = []
        let peer = PeerConnection(endpoint: .hostPort(host: "127.0.0.1", port: AppConstants.defaultPort),
            parameters: NetworkSupport.tcpParameters(keys: [("trusted", PairingStore.secret)]), callbackQueue: .main)
        client = peer
        peer.onStateChange = { [weak peer] state in
            if case .ready = state {
                let hello = HelloMessage(protocolVersion: AppConstants.protocolVersion, deviceName: "Recovery test",
                    displayRequest: DisplayRequest(pixelWidth: 2048, pixelHeight: 1280, refreshRate: 60, quality: .quality,
                                                   sharpWidth: sharp ? 3024 : nil, sharpHeight: sharp ? 1890 : nil),
                    trustedSecret: secret, clientID: id, resumeToken: token, wake: wake, videoReceipts: videoReceipts, camera: camera, insteadOfCable: insteadOfCable, appVersion: appVersion)
                peer?.send(kind: .hello, payload: try! JSONEncoder.deskLink.encode(hello))
            }
        }
        peer.onFrame = { [weak peer] frame in
            kinds.append(frame.kind)
            if frame.kind == .helloAcknowledgement {
                lastAck = try? JSONDecoder.deskLink.decode(HelloAcknowledgement.self, from: frame.payload)
                if lastAck?.accepted == true { peer?.enableHeartbeat() }
            }
        }
        peer.start()
    }
}
