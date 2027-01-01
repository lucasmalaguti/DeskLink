import AppKit
import AVFoundation
import Combine
import Foundation
import Network

// Production ClientController + PeerConnection over real local TLS. All OS
// boundaries which could capture input/microphone/video or change power are inert.
enum PairingStore {
    static let receiverID = "recovery-test-studio"
    static let clientID = "recovery-test-client"
    static let secret = Data(repeating: 0x71, count: 32)
    static var revoked = false
    static var missing = false, cannotSave = false
    static var remembered: [(key: Data, receiverID: String, alias: String)] = []
    static func clientSecret(for alias: String) -> Data? { missing ? nil : revoked ? Data(repeating: 0x11, count: 32) : secret }
    static var names: [String: String] = [:]
    static func identity(for alias: String) -> String { names[alias] ?? alias }
    static func rememberName(_ name: String, of receiverID: String) { names[name] = receiverID }
    static func remember(secret: Data, receiverID: String, alias: String) -> Bool {
        remembered.append((secret, receiverID, alias))
        guard !cannotSave else { return false }
        names[alias] = receiverID; missing = false; revoked = false
        return true
    }
}
struct DiscoveredReceiver {
    static let name = "DeskLink – main Mac"
    var name = Self.name
    var displayName: String { String(name.dropFirst(11)) }
    let endpoints: [NWEndpoint]
    let interface: NWInterface?
    let pairingIdentity: String
    var interfaceName: String? = nil
    var isSharedWiFi = false
    var isWiFi: Bool { isSharedWiFi }
}
final class ReceiverDiscovery: ObservableObject {
    @Published var receivers: [DiscoveredReceiver] = []
    var lastChange = -TimeInterval.infinity
    func start() {}
    func stop() {}
}
struct ClientPreferences {
    static let suite = "com.desklink.tests.client-recovery.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    var quality: VideoQualityProfile { .quality }
    static let sharpImageKey = "sharpImage"
    static var sharp = false
    var sharpImage: Bool { Self.sharp }
    static let receiverNameKey = "lastReceiverName"
    var receiverName: String? { defaults.string(forKey: Self.receiverNameKey) }
    static var manual = true
    static var addresses: [String: [String]] = [:]
    var useManualHost: Bool { Self.manual }
    static var saved = PairingStore.receiverID
    var receiverIdentity: String { PairingStore.identity(for: Self.saved) }
    static var savedInterface = "auto"
    var interfaceName: String { Self.savedInterface }
    static var wifi = true, choices = 0
    var wifiWithoutCable: Bool { Self.wifi }
    var wifiQuality: VideoQualityProfile { .wifiLight }
    func wakeAddresses(for alias: String) -> [String] { Self.addresses[alias] ?? [] }
    func rememberWakeAddresses(_ addresses: [String], for alias: String) { Self.addresses[alias] = addresses }
    var manualHost: String { "127.0.0.1" }
    var hasSavedReceiver: Bool { true }
    func quality(overWiFi: Bool) -> VideoQualityProfile { overWiFi ? .wifiLight : .quality }
    static var wifiChoice: VideoQualityProfile?
    func rememberReceiver(identity: String, interfaceName: String?, isWiFi: Bool) { Self.choices += 1 }
    func rememberQuality(_ quality: VideoQualityProfile, overWiFi: Bool) { if overWiFi { Self.wifiChoice = quality } }
    func matches(receiverIdentity: String, interfaceName: String?) -> Bool {
        interfaceName == Self.savedInterface && PairingStore.identity(for: receiverIdentity) == self.receiverIdentity
    }
}
/// Inert: the real one takes the focus from whatever is in use on this Mac.
enum LocalForeground {
    static var activations = 0
    static func activate() { activations += 1 }
}
final class EventCapture {
    static weak var current: EventCapture?
    static var relocks = 0
    var onPointerDrift: (() -> Void)?
    func reassertRelativePointerMode() { Self.relocks += 1 }
    var isRunning = false
    var isButtonDown = false
    static var stops = 0
    var onEvent: ((WireKind, Data) -> Void)?
    init() { Self.current = self }
    func start(onEvent: @escaping (WireKind, Data) -> Void, onEscapeChord: @escaping () -> Void,
               onPauseChord: @escaping () -> Void) throws { isRunning = true; self.onEvent = onEvent }
    func stop() { isRunning = false; Self.stops += 1 }
}
final class VideoDisplayController {
    static weak var current: VideoDisplayController?
    init() { Self.current = self }
    var onPresented: (() -> Void)?
    var onCursorReappeared: (() -> Void)?
    var onNeedsKeyFrame: (() -> Void)?
    static var notice: String?
    static var alarms = 0
    func setNotice(_ text: String?) { Self.notice = text; if text?.hasPrefix("No image") == true { Self.alarms += 1 } }
    var onDiagnostics: ((String) -> Void)?
    var onFailure: ((String) -> Void)?
    func setSleeping(_ value: Bool) {}
    func present() {}
    func setLocalAccess(_ value: Bool) {}
    func reassertPresentation() { onPresented?() }
    func configure(_ value: VideoStreamConfiguration) {}
    func display(_ value: VideoFrameMessage, whenDone: (() -> Void)? = nil) { whenDone?() }
    func setSenderStatus(_ value: String) {}
    static var stops = 0
    func stop() { Self.stops += 1 }
}
final class MicrophoneCapture {
    var onStatus: ((String) -> Void)?
    func start(send: @escaping (Data, @escaping () -> Void) -> Void) { fatalError("A test must never capture a microphone") }
    func stop() {}
}
enum CameraPermission {
    static var status = AVAuthorizationStatus.authorized
    static var question: ((Bool) -> Void)?
    static func request(_ answer: @escaping (Bool) -> Void) { question = answer }
}
/// Only records what it is told: no camera is ever opened.
final class CameraCapture {
    static weak var current: CameraCapture?
    static var starts = 0, keyFrames = 0, receipts = 0
    static var format: CameraFormat?
    static var send: ((Data, @escaping () -> Void) -> Void)? // Nil while it is off.
    var onProblem: ((String) -> Void)?
    init() { Self.current = self }
    func start(format: CameraFormat, send: @escaping (Data, @escaping () -> Void) -> Void) {
        guard Self.send == nil else { return }
        Self.starts += 1; Self.format = format; Self.send = send
    }
    func stop() { Self.send = nil }
    func delivered() { Self.receipts += 1 }
    func requestKeyFrame() { Self.keyFrames += 1 }
}
final class SessionPower {
    var onChange: ((RemotePowerState) -> Void)?
    func observe() {}
    func keepClientAwake(display: Bool) {}
    func userActivity(force: Bool) {}
    func endSession() {}
    static var displaySleeps = 0
    func sleepClientDisplay() { Self.displaySleeps += 1 }
}
enum WakeOnLAN {
    static var packets: [[String]] = []
    static func wake(addresses: [String]) { packets.append(addresses) }
}
final class DeskLinkLogger {
    static let shared = DeskLinkLogger()
    func info(_ message: String) { if message.hasPrefix("Connecting to") { print("TEST: \(message)") } }
    func warning(_ message: String) { print("TEST: \(message)") }
    func error(_ message: String) { print("TEST expected error: \(message)") }
}

@main enum ClientRecoveryIntegration {
    static var client: ClientController!
    static var listener: NWListener!
    static var host: PeerConnection?
    static var hellos: [HelloMessage] = []
    static var lastToken: String?
    static var rejectNext = false
    static var busyNext = false
    static var asleep = false          // Simulated dark wake: reachable, but not ready.
    static var wakeAfter = Int.max     // Requests needed before the simulated main Mac is awake.
    static var wakeHellos = 0
    static let hardware = ["02:00:00:00:00:01"]
    static var silentHeartbeat = false
    static var answer: (() -> Void)?   // While `holds`, the simulated main Mac is still preparing its display.
    static var holds = false
    static var announcesReceipts = false
    static var announcesCamera = false
    static var announcesVersion = false
    static var offers: [Bool] = []
    static var received: [WireKind] = []
    static var checks = 0

    @MainActor static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        UserDefaults.standard.setVolatileDomain(["desklinkMicrophoneEnabled": false, "desklinkCameraEnabled": false], forName: UserDefaults.argumentDomain)
        Task { @MainActor in await run() }
        NSApp.run()
    }
    @MainActor static func check(_ value: Bool, _ message: String) {
        if !value { print("FAIL: \(message)"); finish(1) }
        checks += 1; print("PASS: \(message)"); fflush(stdout)
    }
    @MainActor static func until(_ label: String, seconds: Double = 6, _ predicate: () -> Bool) async {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while !predicate(), ProcessInfo.processInfo.systemUptime < deadline {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        check(predicate(), label)
    }
    @MainActor static func run() async {
        let service = NWEndpoint.service(name: "Main Mac", type: AppConstants.bonjourType, domain: "local.", interface: nil)
        let matching = NetworkSupport.IPv4Subnet(address: IPv4Address("10.77.77.2")!, netmask: IPv4Address("255.255.255.0")!)
        let different = NetworkSupport.IPv4Subnet(address: IPv4Address("192.168.5.2")!, netmask: IPv4Address("255.255.255.0")!)
        let ipv4 = NWEndpoint.hostPort(host: "10.77.77.1", port: AppConstants.defaultPort)
        let ipv6 = NWEndpoint.hostPort(host: NWEndpoint.Host("fe80::12%bridge0"), port: AppConstants.defaultPort)
        func bridge(_ v4: String?, _ v6: String?, _ subnets: [NetworkSupport.IPv4Subnet]) -> [NWEndpoint] {
            NetworkSupport.bridgeEndpoints(ipv4: v4, ipv6: v6, interfaceName: "bridge0",
                                            localSubnets: subnets, service: service)
        }
        check(bridge("10.77.77.1", "fe80::12%en5", [matching]) == [ipv4, ipv6, service],
              "Reachable bridge IPv4 comes first; IPv6 is scoped to the local bridge")
        check(bridge("10.77.77.1", nil, [matching]) == [ipv4, service],
              "Bridge still works when the main Mac has no IPv6 address")
        check(bridge("10.77.77.1", "fe80::12", [different]) == [ipv6, service] &&
              bridge(nil, "fe80::12", []) == [ipv6, service],
              "IPv6-only and different IPv4 subnets retain the legacy bridge route")
        check(bridge("invalid", "invalid", [matching]) == [service] &&
              bridge("10.77.77.2", nil, [matching]) == [service],
              "Invalid and local-self addresses are not used as direct targets")

        do {
            listener = try NWListener(using: NetworkSupport.tcpParameters(keys: [("pairing", Pairing.transportKey), ("trusted", PairingStore.secret)]),
                                      on: AppConstants.defaultPort)
        } catch { print(error); finish(1) }
        listener.newConnectionHandler = { connection in
            let peer = PeerConnection(acceptedConnection: connection, queue: .main)
            host = peer
            peer.onFrame = { [weak peer] wire in
                received.append(wire.kind)
                if let peer, wire.kind == .pairingStart || wire.kind == .pairingConfirmation { answerPairing(peer, wire); return }
                if wire.kind == .cameraOffer, let offer = try? JSONDecoder.deskLink.decode(CameraOffer.self, from: wire.payload) {
                    offers.append(offer.available)
                }
                guard let peer, wire.kind == .hello,
                      let hello = try? JSONDecoder.deskLink.decode(HelloMessage.self, from: wire.payload) else { return }
                hellos.append(hello)
                if asleep, hello.wake == true {
                    wakeHellos += 1
                    if wakeHellos >= wakeAfter { asleep = false }
                }
                if busyNext {
                    busyNext = false
                    let reply = HelloAcknowledgement(accepted: false, message: "Another Mac is already connected.", retryable: true)
                    peer.sendAndFinish(kind: .helloAcknowledgement, payload: try! JSONEncoder.deskLink.encode(reply))
                } else if asleep && !rejectNext {
                    let reply = HelloAcknowledgement(accepted: false, message: "Em repouso.", retryable: true,
                                                     waking: hello.wake)
                    peer.sendAndFinish(kind: .helloAcknowledgement, payload: try! JSONEncoder.deskLink.encode(reply))
                } else if rejectNext {
                    rejectNext = false
                    let reply = HelloAcknowledgement(accepted: false, message: "The access was removed.")
                    peer.sendAndFinish(kind: .helloAcknowledgement, payload: try! JSONEncoder.deskLink.encode(reply))
                } else {
                    lastToken = UUID().uuidString
                    let reply = HelloAcknowledgement(accepted: true, message: "Test", receiverID: PairingStore.receiverID,
                        trustedSecret: PairingStore.secret, wakeAddresses: hardware, resumeToken: lastToken, microphoneSupported: true,
                        videoReceipts: announcesReceipts ? true : nil, camera: announcesCamera ? true : nil, appVersion: announcesVersion ? "0.9.1" : nil)
                    let accept = {
                        peer.send(kind: .helloAcknowledgement, payload: try! JSONEncoder.deskLink.encode(reply))
                        peer.send(kind: .powerState, payload: Data(RemotePowerState.awake.rawValue.utf8))
                        peer.send(kind: .microphoneStatus,
                            payload: try! JSONEncoder.deskLink.encode(MicrophoneStatus(available: false, message: "No microphone in tests")))
                        if !silentHeartbeat { peer.enableHeartbeat() }
                    }
                    if holds { answer = accept } else { accept() }
                }
            }
            peer.start()
        }
        // `port` is set before the socket accepts anything; wait for the actual state.
        var listening = false
        listener.stateUpdateHandler = { state in
            if case .ready = state { listening = true } else { print("TEST: listener on \(AppConstants.defaultPort): \(state)") }
        }
        listener.start(queue: .main)
        await until("Isolated TLS listener is ready") { listening }
        client = ClientController(wakeWindow: 3, wakeInterval: 0.4, sleepGrace: 1, videoNoticeDelay: 0.6)
        // Independent parts, so that the script can run them at the same time.
        if let part = CommandLine.arguments.last, part.hasPrefix("wake") {
            let receiver = DiscoveredReceiver(endpoints: [.hostPort(host: "127.0.0.1", port: AppConstants.defaultPort)],
                                              interface: nil, pairingIdentity: PairingStore.receiverID)
            if part == "wake-session" { await runWakeChecks(receiver: receiver) } else { await runIdleWakeChecks(receiver: receiver) }
            print("PASS: \(checks) client wake checks; no packet sent, no physical capture or power change.")
            finish(0)
        }
        if CommandLine.arguments.contains("camera") { await runCameraChecks() }
        if CommandLine.arguments.last?.hasPrefix("route") == true { await runRouteChecks() }
        if CommandLine.arguments.contains("pairing") { await runPairingChecks() }
        // Custom test AppConstants isolates this from a running DeskLink app.
        ClientPreferences.sharp = true
        ClientPanel.shared = ClientPanel(hardware: FakePanel())
        client.connect(host: "127.0.0.1", pairingCode: "", quality: .quality)
        await until("Production client authenticates and starts its inert capture") { client.status == .active && EventCapture.current?.isRunning == true }
        check(hellos[0].protocolVersion == AppConstants.protocolVersion && hellos[0].clientID == PairingStore.clientID,
              "The client advertises a stable identity")
        check(hellos[0].wake == true && WakeOnLAN.packets.isEmpty,
              "A connection the user asks for may wake the main Mac; nothing is sent to unknown hardware")
        check(ClientPreferences.addresses == ["127.0.0.1": hardware, PairingStore.receiverID: hardware],
              "Hardware addresses are remembered for the route used and for the main Mac itself")
        check(hellos[0].videoReceipts == true, "Client offers to confirm video frames")
        check(hellos[0].displayRequest.isSharp && hellos[0].displayRequest.pixelWidth == 2048, "The sharp option reaches the main Mac")
        ClientPanel.shared.show(imageWidth: 3024, imageHeight: 1964) // As during a real sharp session.
        let picture = VideoFrameMessage(sequenceNumber: 1, isKeyFrame: true, encodedSample: Data([1, 2, 3])).encoded
        for _ in 0..<3 { host?.send(kind: .videoFrame, payload: picture) }
        VideoDisplayController.current?.onNeedsKeyFrame?()
        await until("Frames from an older main Mac are shown") { client.receivedVideoFrameCount == 3 }
        check(!received.contains(.videoReceived) && !received.contains(.videoKeyFrameRequest),
              "An older main Mac never receives messages it would reject")
        announcesReceipts = true
        let firstToken = lastToken
        host?.cancel()
        await until("Network loss enters reconnecting state") { client.status == .reconnecting }
        check(client.isBusy && EventCapture.current?.isRunning == false, "Reconnecting releases local input but remains cancelable by the session shortcut")
        await until("Client reconnects automatically without re-entering a code") { client.status == .active && hellos.count == 2 }
        check(hellos[1].resumeToken == firstToken
              && hellos[1].trustedSecret == PairingStore.secret, "Resume uses saved credentials and the previous session token")
        check(hellos[1].displayRequest == hellos[0].displayRequest, "Recovery preserves requested resolution, refresh, quality and sharpness")
        ClientPreferences.sharp = false
        for _ in 0..<3 { host?.send(kind: .videoFrame, payload: picture) }
        host?.send(kind: .videoFrame, payload: Data([1])) // Unreadable, but it did arrive.
        await until("Every frame is confirmed, readable or not") { received.filter { $0 == .videoReceived }.count == 4 }
        VideoDisplayController.current?.onNeedsKeyFrame?()
        await until("A discarded image asks for a complete frame") { received.filter { $0 == .videoKeyFrameRequest }.count == 1 }
        check(hellos[1].wake == nil && WakeOnLAN.packets.isEmpty, "Automatic recovery never asks the main Mac to wake")
        try? await Task.sleep(nanoseconds: 9_000_000_000)
        check(client.status == .active && hellos.count == 2, "Bidirectional heartbeat keeps an idle connection alive")
        host?.cancel()
        await until("Second interruption schedules recovery") { client.status == .reconnecting }
        client.disconnect()
        try? await Task.sleep(nanoseconds: 2_200_000_000)
        check(client.status == .idle && hellos.count == 2 && EventCapture.current?.isRunning == false,
              "Explicit disconnect cancels scheduled recovery and leaves local control intact")
        client.connect(host: "127.0.0.1", pairingCode: "", quality: .quality)
        await until("A new manual session can start after canceling recovery") { client.status == .active && hellos.count == 3 }
        host?.sendAndFinish(kind: .goodbye)
        await until("Explicit receiver Goodbye ends the session") { client.status == .idle }
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        check(hellos.count == 3, "Receiver-initiated disconnect does not reconnect behind the user's back")
        client.connect(host: "127.0.0.1", pairingCode: "", quality: .quality)
        await until("Session is ready for revocation test") { client.status == .active && hellos.count == 4 }
        rejectNext = true
        host?.cancel()
        await until("Revoked credentials stop automatic recovery", seconds: 8) { client.status == .error && hellos.count == 5 }
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        check(hellos.count == 5 && EventCapture.current?.isRunning == false, "Authentication refusal neither loops nor captures input")
        silentHeartbeat = true
        client.connect(host: "127.0.0.1", pairingCode: "", quality: .quality)
        await until("Session starts against a peer which stops acknowledging heartbeat") { client.status == .active && hellos.count == 6 }
        await until("Heartbeat detects a silent but still open socket", seconds: 12) { client.status == .reconnecting }
        check(EventCapture.current?.isRunning == false, "Silent-link timeout restores local input before retrying")
        client.disconnect()
        silentHeartbeat = false

        // Open a TCP socket which never completes TLS, so this exercises the
        // short pre-pairing deadline instead of relying on a refused port.
        let stalledParameters = NWParameters.tcp
        stalledParameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let stalledListener = try! NWListener(using: stalledParameters)
        var stalledListening = false
        var stalled: NWConnection?
        stalledListener.stateUpdateHandler = { state in
            if case .ready = state { stalledListening = true }
            if case .failed(let error) = state { print("Stalled listener error: \(error)") }
        }
        stalledListener.newConnectionHandler = { incoming in
            stalled = incoming
            incoming.start(queue: .main)
        }
        stalledListener.start(queue: .main)
        await until("Stalled first destination is ready to accept TCP") {
            stalledListening && (stalledListener.port?.rawValue ?? 0) > 0
        }
        let receiver = DiscoveredReceiver(endpoints: [
            .hostPort(host: "127.0.0.1", port: stalledListener.port!),
            .hostPort(host: "127.0.0.1", port: AppConstants.defaultPort)
        ], interface: nil, pairingIdentity: PairingStore.receiverID)
        client.connect(to: receiver, pairingCode: "", quality: .quality)
        await until("Client attempts the stalled first destination") { stalled != nil }
        await until("Client advances to the next destination and authenticates", seconds: 6) {
            client.status == .active && hellos.count == 7
        }
        let fallbackToken = lastToken
        client.discovery.receivers = [DiscoveredReceiver(endpoints: [receiver.endpoints[1]],
                                                         interface: nil, pairingIdentity: receiver.pairingIdentity)]
        host?.cancel()
        await until("Reconnect uses refreshed destinations for the same saved route") {
            client.status == .active && hellos.count == 8
        }
        check(hellos[7].resumeToken == fallbackToken && hellos[7].trustedSecret == PairingStore.secret,
              "Address changes preserve authenticated resume and do not prompt for a code")
        client.disconnect()
        stalled?.cancel()
        stalledListener.cancel()

        // Quitting: run outside the main queue's current block, as AppKit does.
        client.connect(host: "127.0.0.1", pairingCode: "", quality: .quality)
        await until("Session is ready for the quit test") { client.status == .active && hellos.count == 9 }
        var farewell = false, quitTime = TimeInterval.infinity
        let previous = host?.onFrame
        host?.onFrame = { frame in if frame.kind == .releaseAll { farewell = true }; previous?(frame) }
        RunLoop.main.perform {
            let start = ProcessInfo.processInfo.systemUptime
            client.shutdown()
            quitTime = ProcessInfo.processInfo.systemUptime - start
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
        await until("Quitting the app tells the main Mac that the session is over") { farewell }
        await until("Quitting is not held up") { quitTime < 0.6 }
        check(EventCapture.current?.isRunning == false, "Quitting releases local input")
        print("PASS: \(checks) production client recovery checks; physical capture, audio and power untouched.")
        finish(0)
    }
    @MainActor static func gesture() {
        let move = PointerMoveMessage(eventType: CGEventType.mouseMoved.rawValue, deltaX: 4, deltaY: 1, flags: 0, button: 0)
        EventCapture.current?.onEvent?(.pointerMove, move.encoded)
    }

    /// What answers a pairing in place of the main Mac.
    enum Answer {
        case honest
        case knowsNoCode
        case skipsProof
        case refuses(String)
        case pretendsSession
        case floods
    }
    static var code = "482913"
    static var answers = Answer.honest
    static var pairing: Pairing.MainMac?

    static func answerPairing(_ peer: PeerConnection, _ wire: WireFrame) {
        func send<T: Encodable>(_ kind: WireKind, _ value: T) { peer.send(kind: kind, payload: try! JSONEncoder.deskLink.encode(value)) }
        if wire.kind == .pairingStart {
            let start = try! JSONDecoder.deskLink.decode(Pairing.Start.self, from: wire.payload)
            switch answers {
            case .refuses(let reason):
                peer.sendAndFinish(kind: .pairingRefused, payload: Data(reason.utf8))
            case .pretendsSession:
                send(.helloAcknowledgement, HelloAcknowledgement(accepted: true, message: "Welcome", receiverID: PairingStore.receiverID,
                                                                 trustedSecret: Data(repeating: 9, count: 32)))
            case .floods:
                send(.pairingReply, Pairing.Reply(mainMacID: String(repeating: "x", count: 100_000), share: start.share))
            default:
                var known = code
                if case .knowsNoCode = answers { known = "000000" }
                pairing = try! Pairing.MainMac(code: known, id: PairingStore.receiverID, start: start)
                send(.pairingReply, pairing!.reply)
            }
            return
        }
        let confirmation = try! JSONDecoder.deskLink.decode(Pairing.Confirmation.self, from: wire.payload)
        let result = try! pairing!.result(delivering: PairingStore.secret)
        switch answers {
        case .honest where !pairing!.accepts(confirmation):
            peer.sendAndFinish(kind: .pairingRefused, payload: Data(Pairing.Refusal.wrongCode.rawValue.utf8))
        case .skipsProof:
            send(.pairingResult, Pairing.Result(tag: Data(count: 64), sealedKey: result.sealedKey))
        default:
            // Like the real one: the code is spent.
            if case .honest = answers { code = String(format: "%06d", (Int(code)! + 1) % 1_000_000) }
            send(.pairingResult, result)
        }
    }

    @MainActor static func runPairingChecks() async {
        PairingStore.missing = true
        let here = NWEndpoint.hostPort(host: "127.0.0.1", port: AppConstants.defaultPort)
        let receiver = DiscoveredReceiver(endpoints: [here], interface: nil, pairingIdentity: PairingStore.receiverID)
        func starts() -> Int { EventCapture.current?.isRunning == true ? 1 : 0 }
        client.connect(to: receiver, pairingCode: "", quality: .quality)
        check(client.status == .error && client.statusMessage.contains("6-digit"), "Without a saved pairing, the code is needed")

        for (answer, expected, label) in [
            (Answer.knowsNoCode, "couldn't prove", "A Mac which doesn't know the code is found out"),
            (.skipsProof, "couldn't prove", "So is one which skips its proof"),
            (.pretendsSession, "couldn't prove", "and one which starts a session without pairing"),
            (.floods, "Invalid network frame", "A huge answer is refused before it is read"),
            (.refuses("paused"), "choose New Code", "A paused main Mac says what to do there"),
            (.refuses("busy"), "already connected", "A busy main Mac is reported"),
            (.refuses("incompatible"), "Update both", "Another version is reported"),
            (.refuses("Enter your password at example.com"), "refused to pair", "A stranger's text is never shown")
        ] {
            answers = answer; received = []
            client.connect(to: receiver, pairingCode: code, quality: .quality)
            await until("\(label): the pairing ends") { client.status == .error && client.statusMessage.contains(expected) }
            try? await Task.sleep(nanoseconds: 300_000_000)
            check(PairingStore.remembered.isEmpty && hellos.isEmpty && !received.contains(.hello) && starts() == 0
                  && client.status == .error && !client.statusMessage.contains("example.com"), label)
        }
        answers = .honest; received = []
        client.connect(to: receiver, pairingCode: "111111", quality: .quality)
        await until("A wrong code ends the pairing") { client.status == .error && client.statusMessage.contains("isn't right") }
        try? await Task.sleep(nanoseconds: 700_000_000)
        check(received == [.pairingStart, .pairingConfirmation] && PairingStore.remembered.isEmpty && client.completedPairings == 0, "A wrong code is tried once, never again by itself")

        received = []
        client.connect(to: DiscoveredReceiver(endpoints: [.hostPort(host: "127.0.0.1", port: 9), here], interface: nil,
                                              pairingIdentity: PairingStore.receiverID), pairingCode: code.prefix(3) + " " + code.suffix(3), quality: .quality)
        await until("The right code ends in a session, even on the second address") { client.status == .active && EventCapture.current?.isRunning == true }
        check(Array(received.prefix(3)) == [.pairingStart, .pairingConfirmation, .hello] && hellos.count == 1, "First the key, then one session")
        check(hellos[0].trustedSecret == PairingStore.secret && PairingStore.remembered.first?.key == PairingStore.secret
              && PairingStore.remembered.first?.alias == PairingStore.receiverID && client.pairingMessage.isEmpty, "The key received is the one saved and used")
        client.disconnect()
        await until("The session ends") { client.status == .idle }
        received = []
        client.connect(to: receiver, pairingCode: "", quality: .quality)
        await until("The next session needs no code") { client.status == .active }
        check(!received.contains(.pairingStart), "and pairs no more")
        client.disconnect()
        await until("That session ends too") { client.status == .idle }

        PairingStore.missing = true; PairingStore.remembered = []; busyNext = true
        let paired = client.completedPairings
        client.connect(to: receiver, pairingCode: code, quality: .quality)
        await until("A main Mac which can't start the session says so") { client.status == .error && client.statusMessage.contains("already connected") }
        check(PairingStore.remembered.count == 1 && !PairingStore.missing && client.completedPairings == paired + 1,
              "The pairing is kept and the window told to clear the code, because it is spent")
        client.connect(to: receiver, pairingCode: "", quality: .quality)
        await until("Trying again without a code connects") { client.status == .active }
        client.disconnect()
        await until("The session after a refusal ends") { client.status == .idle }
        PairingStore.revoked = true
        client.connect(to: receiver, pairingCode: code, quality: .quality)
        await until("A new code replaces a pairing which the main Mac removed") { client.status == .active }
        client.disconnect()
        await until("The replaced pairing's session ends") { client.status == .idle }
        PairingStore.missing = true; PairingStore.cannotSave = true
        client.connect(host: "127.0.0.1", pairingCode: code, quality: .quality)
        await until("A locked Keychain doesn't prevent this session") { client.status == .active }
        check(client.pairingMessage.contains("Keychain"), "but the user learns that the code will be needed again")
        client.disconnect()
        await until("The last session ends") { client.status == .idle }
        print("PASS: \(checks) client pairing checks; no packet sent, no physical capture or power change.")
        finish(0)
    }

    @MainActor static func runCameraChecks() async {
        func ask(_ wanted: Bool, _ message: String = "Pronta.", keyFrame: Bool? = nil) {
            let status = CameraStatus(wanted: wanted, message: message, keyFrame: keyFrame)
            host?.send(kind: .cameraStatus, payload: try! JSONEncoder.deskLink.encode(status))
        }
        func settle() async { try? await Task.sleep(nanoseconds: 300_000_000) }
        var isOn: Bool { CameraCapture.send != nil }
        func connect() async {
            let count = hellos.count
            client.connect(host: "127.0.0.1", pairingCode: "", quality: .quality)
            await until("Session \(count + 1) starts") { client.status == .active && hellos.count == count + 1 }
        }

        check(!client.cameraEnabled && client.cameraMessage == "Camera off.", "The camera is off by default")
        client.setCameraEnabled(true)
        await connect(); await settle()
        check(hellos.last?.camera == true && offers.isEmpty, "An older main Mac never receives camera messages")
        check(client.cameraMessage.contains("Update DeskLink on the main Mac"), "and the user is told to update it")
        let update = UpdateMessage(step: .prepare, version: "0.9.1"), request = try! JSONEncoder.deskLink.encode(update)
        client.send(update); await settle()
        check(hellos.last?.appVersion == "0.9.0" && client.otherVersion == nil && !received.contains(.update), "nor does it receive requests to update")
        client.disconnect(); client.setCameraEnabled(false)
        announcesCamera = true; announcesVersion = true

        var asked: [UpdateMessage] = []
        client.onUpdateMessage = { asked.append($0) }
        await connect()
        check(client.otherVersion == AppVersion("0.9.1"), "The version of the main Mac is known in the session")
        client.send(update); host?.send(kind: .update, payload: Data("{}".utf8)); host?.send(kind: .update, payload: request)
        await until("Requests to update go both ways") { received.contains(.update) && !asked.isEmpty }
        check(asked == [update], "An unreadable request is ignored")
        client.disconnect(); client.send(update); host?.send(kind: .update, payload: request); await settle()
        check(asked.count == 1 && received.filter { $0 == .update }.count == 1, "and nothing is sent or obeyed after the session")

        await connect(); ask(true); await settle()
        check(offers.isEmpty && !isOn && !client.cameraInUse, "A main Mac cannot turn on a camera the user did not allow")
        CameraPermission.status = .notDetermined
        client.setCameraEnabled(true)
        check(client.inputPaused && CameraPermission.question != nil, "The macOS question is asked with local input free")
        ask(true); await settle()
        check(offers.isEmpty && !isOn, "Nothing is offered before the answer")
        CameraPermission.status = .denied; CameraPermission.question?(false)
        await until("A refusal is explained") { client.cameraMessage.contains("Allow DeskLink in System Settings") }
        CameraPermission.status = .authorized; CameraPermission.question?(true)
        await until("Permission alone does not resume the session") { client.cameraMessage.contains("paused") }
        check(offers.isEmpty && !isOn, "nor turn the camera on")
        client.resumeInput()
        await until("Resuming offers the camera") { offers == [true] }
        check(!isOn, "Offering is not turning it on")
        ask(false, "Message from the main Mac"); await until("The main Mac explains its state") { client.cameraMessage == "Message from the main Mac" }

        ask(true); await until("The camera turns on when an app of the main Mac opens it") { isOn && client.cameraInUse }
        check(CameraCapture.format == CameraFormat(quality: .quality), "with the format of the session's profile")
        ask(true); ask(true, keyFrame: true)
        await until("A complete image can be requested") { CameraCapture.keyFrames == 1 }
        check(CameraCapture.starts == 1, "Repeated requests do not restart it")
        var completed = 0
        for _ in 0..<3 { CameraCapture.send?(Data([1, 0, 5])) { completed += 1 } }
        await until("Images leave through the session") { received.filter { $0 == .cameraFrame }.count == 3 && completed == 3 }
        host?.send(kind: .cameraReceived); await until("Receipts reach the camera") { CameraCapture.receipts == 1 }
        CameraCapture.current?.onProblem?("Camera in use")
        check(client.cameraMessage == "Camera in use", "A problem with the camera is shown")
        ask(false); await until("It turns off when the app closes it") { !isOn && !client.cameraInUse }

        // Each of these must turn it off at once, without waiting for the main Mac.
        func turnOn(_ label: String) async { ask(true); await until("On again before: \(label)") { isOn } }
        await turnOn("pause")
        offers = []; client.pauseInput()
        check(!isOn && !client.cameraInUse, "Pausing turns it off at once")
        await until("and withdraws the offer") { offers == [false] }
        ask(true); await settle()
        check(!isOn, "The main Mac cannot turn it on during a pause")
        client.resumeInput(); await until("Resuming offers it again") { offers == [false, true] }
        await settle()
        check(!isOn, "but waits for a new request")
        await turnOn("the option")
        client.setCameraEnabled(false)
        check(!isOn && client.cameraMessage == "Camera off.", "Unchecking the option turns it off at once")
        ask(true); await settle(); check(!isOn, "and keeps it off")
        client.setCameraEnabled(true); await turnOn("Main Mac sleep")
        host?.send(kind: .powerState, payload: Data(RemotePowerState.displaysAsleep.rawValue.utf8))
        await until("Main Mac sleep turns it off") { !isOn && client.cameraMessage.contains("main Mac sleeps") }
        host?.send(kind: .powerState, payload: Data(RemotePowerState.awake.rawValue.utf8))
        await until("Waking offers it again") { offers.last == true && client.remotePower == .awake }
        await turnOn("network loss")
        host?.cancel(); await until("Network loss turns it off") { client.status == .reconnecting && !isOn }
        offers = []
        await until("The offer returns with the session") { client.status == .active && offers == [true] }
        await settle(); check(!isOn, "The previous request does not survive a reconnection")
        await turnOn("disconnect")
        client.disconnect()
        check(!isOn && !client.cameraInUse && client.cameraMessage.contains("turns on only while"), "Disconnecting turns it off at once")
        await connect(); await until("Offered in a new session") { offers.last == true }
        await turnOn("goodbye")
        host?.sendAndFinish(kind: .goodbye); await until("The end of the session on the main Mac turns it off") { !isOn && client.status == .idle }
        UserDefaults.standard.removeObject(forKey: "desklinkCameraEnabled")
        print("PASS: \(checks) client camera checks; no camera was opened.")
        finish(0)
    }

    /// Full system sleep: the main Mac announces it, then the network goes away.
    @MainActor static func putMainMacToSleep(_ label: String) async {
        asleep = true; wakeAfter = .max; wakeHellos = 0
        host?.send(kind: .powerState, payload: Data(RemotePowerState.systemAsleep.rawValue.utf8))
        await until("\(label): client learns that the main Mac is asleep") { client.remotePower == .systemAsleep }
        host?.cancel()
        await until("\(label): session waits for the main Mac") { client.status == .sleeping }
    }

    @MainActor static func runWakeChecks(receiver: DiscoveredReceiver) async {
        // 1. In a session: only a gesture wakes, and it is repeated until answered.
        client.connect(to: receiver, pairingCode: "", quality: .quality)
        await until("Session is ready for the sleep test") { client.status == .active && client.remotePower == .awake }
        let sleeps = SessionPower.displaySleeps
        await putMainMacToSleep("In session")
        check(SessionPower.displaySleeps == sleeps + 1 && EventCapture.current?.isRunning == true,
              "Main Mac sleep darkens this display and keeps listening for a gesture")
        var count = hellos.count
        WakeOnLAN.packets = []
        gesture()
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        check(hellos.count == count && WakeOnLAN.packets.isEmpty, "Movement left over from putting the main Mac to sleep does not wake it, nor does waiting")
        wakeAfter = 3
        gesture()
        await until("Gesture sends a wake packet and shows progress") {
            !WakeOnLAN.packets.isEmpty && VideoDisplayController.notice == "Waking the main Mac…"
        }
        await until("Repeated requests wake the main Mac and restore the session", seconds: 8) {
            client.status == .active && client.remotePower == .awake
        }
        check(wakeHellos == 3 && hellos.suffix(3).allSatisfy { $0.wake == true } && WakeOnLAN.packets.count > 1,
              "Each attempt carries the request, and the packet is repeated in case one is lost")
        check(WakeOnLAN.packets.allSatisfy { $0 == hardware } && VideoDisplayController.notice == nil,
              "Packets target the main Mac and the notice disappears once awake")
        let settled = WakeOnLAN.packets.count
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        check(WakeOnLAN.packets.count == settled, "An awake main Mac receives no further wake packets")

        // The main Mac cannot capture: say why instead of leaving a black panel.
        let sendVideo = { (kind: WireKind, text: String) in host?.send(kind: kind, payload: Data(text.utf8)) }
        sendVideo(.videoError, "Reason A")
        await until("A video failure reaches the client") { client.videoErrorMessage == "Reason A" }
        sendVideo(.videoStatus, "Video on")
        try? await Task.sleep(nanoseconds: 900_000_000)
        check(VideoDisplayController.alarms == 0 && client.videoErrorMessage.isEmpty, "A failure which recovers by itself shows no alarm")
        sendVideo(.videoError, "Reason A"); sendVideo(.videoError, "Reason B")
        await until("A lasting failure is explained on the black panel") { VideoDisplayController.notice?.contains("Reason B") == true }
        check(client.status == .active && EventCapture.current?.isRunning == true, "Keyboard and trackpad keep working without an image")
        sendVideo(.videoStatus, "Video on")
        await until("The explanation disappears once the image is back") { VideoDisplayController.notice == nil }
        sendVideo(.videoError, "Reason C")
        await until("The next failure is explained too") { VideoDisplayController.notice?.contains("Reason C") == true }
        host?.send(kind: .powerState, payload: Data(RemotePowerState.displaysAsleep.rawValue.utf8))
        await until("Going to sleep removes the explanation") { client.remotePower == .displaysAsleep && VideoDisplayController.notice == nil }
        host?.send(kind: .powerState, payload: Data(RemotePowerState.awake.rawValue.utf8))
        await until("Session is awake again after the video checks") { client.remotePower == .awake }

        // The local pointer came back while the session was kept through the sleep.
        LocalForeground.activations = 0; EventCapture.relocks = 0
        EventCapture.current?.onPointerDrift?()
        await until("A loose local pointer is anchored again without reconnecting") { EventCapture.relocks == 1 }
        check(LocalForeground.activations == 1 && client.status == .active, "DeskLink returns to the front, where macOS honours the anchor")
        (0..<20).forEach { _ in EventCapture.current?.onPointerDrift?(); VideoDisplayController.current?.onCursorReappeared?() }
        try? await Task.sleep(nanoseconds: 300_000_000)
        check(EventCapture.relocks == 1, "Repeated symptoms do not cause a storm of recoveries")
        LocalSession.readLock = { true }
        try? await Task.sleep(nanoseconds: 900_000_000)
        VideoDisplayController.current?.onCursorReappeared?()
        check(EventCapture.relocks == 1 && LocalForeground.activations == 1, "Nothing is brought over the lock screen")
        LocalSession.readLock = { false }
        VideoDisplayController.current?.onCursorReappeared?()
        check(EventCapture.relocks == 2 && LocalForeground.activations == 2, "A visible cursor is handled once the screen is unlocked")
        client.pauseInput()
        let paused = (EventCapture.relocks, LocalForeground.activations)
        try? await Task.sleep(nanoseconds: 2_100_000_000)
        EventCapture.current?.onPointerDrift?(); VideoDisplayController.current?.onCursorReappeared?()
        try? await Task.sleep(nanoseconds: 100_000_000)
        check(paused == (EventCapture.relocks, LocalForeground.activations), "Local use of the companion keeps its own pointer")
        client.resumeInput()
        check(client.isInputCaptured && !client.inputPaused, "Dedicated input resumes for the remaining checks")

        // 2. Nobody answers: stop at the limit, then a new gesture starts over.
        await putMainMacToSleep("Unanswered")
        try? await Task.sleep(nanoseconds: 1_700_000_000) // Gesture throttle.
        gesture()
        await until("Request is given up after its time limit", seconds: 8) {
            VideoDisplayController.notice?.hasPrefix("The main Mac didn't respond") == true && client.status == .sleeping
        }
        try? await Task.sleep(nanoseconds: 600_000_000)
        count = hellos.count
        let given = WakeOnLAN.packets.count
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        check(hellos.count == count && WakeOnLAN.packets.count == given && EventCapture.current?.isRunning == true,
              "An unanswered request stops trying but still accepts another gesture")
        wakeAfter = wakeHellos + 1
        for _ in 0..<30 { gesture(); try? await Task.sleep(nanoseconds: 50_000_000) } // Never stops moving.
        await until("Continuous movement cannot postpone the attempt") { client.status == .active && client.remotePower == .awake }

        // A gesture between "screens off" and "system asleep" is older than the sleep.
        host?.send(kind: .powerState, payload: Data(RemotePowerState.displaysAsleep.rawValue.utf8))
        await until("Client learns that only the screens are off") { client.remotePower == .displaysAsleep }
        try? await Task.sleep(nanoseconds: 1_700_000_000)
        WakeOnLAN.packets = []
        gesture()
        await until("Screens-off gesture still wakes at once") { !WakeOnLAN.packets.isEmpty }
        host?.send(kind: .powerState, payload: Data(RemotePowerState.systemAsleep.rawValue.utf8))
        await until("Full sleep follows") { client.remotePower == .systemAsleep }
        let beforeSleep = WakeOnLAN.packets.count
        try? await Task.sleep(nanoseconds: 900_000_000)
        check(WakeOnLAN.packets.count == beforeSleep, "A sleep requested after the gesture is respected")
        host?.send(kind: .powerState, payload: Data(RemotePowerState.awake.rawValue.utf8))
        await until("Main Mac awake again") { client.remotePower == .awake }

        // 3. Revoked while asleep: final, no loop and no captured input.
        await putMainMacToSleep("Revoked")
        try? await Task.sleep(nanoseconds: 1_700_000_000)
        rejectNext = true
        gesture()
        await until("Revoked credentials end the wake attempt") { client.status == .error }
        count = hellos.count
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        check(hellos.count == count && EventCapture.current?.isRunning == false && VideoDisplayController.notice == nil,
              "A refusal while waking releases input and does not retry")
    }

    /// Without a session: from the button or the shortcut.
    @MainActor static func runIdleWakeChecks(receiver: DiscoveredReceiver) async {
        ClientPreferences.saved = PairingStore.receiverID
        // 4. No session and nothing announced: the saved main Mac is probably asleep.
        ClientPreferences.manual = false
        client.discovery.receivers = []
        ClientPreferences.addresses = [:]
        client.connectUsingSavedPreferences()
        check(client.status == .error && !client.isWakingMainMac, "Unknown hardware keeps the previous unavailable-route error")
        ClientPreferences.addresses = [PairingStore.receiverID: hardware]
        client.disconnect()
        WakeOnLAN.packets = []
        asleep = true; wakeHellos = 0; wakeAfter = 2
        client.connectUsingSavedPreferences()
        check(client.isWakingMainMac && client.isBusy && !client.isActive && EventCapture.current?.isRunning == false,
              "Saved main Mac which is not announced is woken without taking over local input")
        await until("Packets repeat while the main Mac is not announced") { WakeOnLAN.packets.count >= 2 }
        client.discovery.receivers = [receiver]
        await until("Main Mac is reached once Bonjour returns, then becomes ready", seconds: 8) { client.status == .active }
        check(!client.isWakingMainMac && wakeHellos == 2, "Waking from idle ends in a normal session")
        client.disconnect()

        // 5. Cancel and time limit from idle.
        client.discovery.receivers = []
        asleep = true; wakeAfter = .max
        client.connectUsingSavedPreferences()
        client.disconnect()
        let count = hellos.count, cancelled = WakeOnLAN.packets.count
        try? await Task.sleep(nanoseconds: 1_300_000_000)
        check(client.status == .idle && hellos.count == count && WakeOnLAN.packets.count == cancelled,
              "The shortcut cancels waking and nothing keeps running")
        client.connectUsingSavedPreferences()
        await until("Waking from idle has a time limit and explains it", seconds: 8) {
            client.status == .error && client.statusMessage.contains("didn't wake within")
        }

        // An announcement may come without its details for a while, and then the main Mac
        // is known by name alone. Whichever form was saved, it is the same main Mac.
        asleep = false
        client.discovery.receivers = [receiver]
        client.connect(to: receiver, pairingCode: "", quality: .quality)
        await until("A proven session starts") { client.status == .active }
        client.disconnect()
        check(PairingStore.names[DiscoveredReceiver.name] == PairingStore.receiverID, "A proven session also teaches the main Mac's name")
        let byName = DiscoveredReceiver(endpoints: receiver.endpoints, interface: nil, pairingIdentity: DiscoveredReceiver.name)
        var token = lastToken
        client.connect(to: byName, pairingCode: "", quality: .quality)
        await until("The main Mac announced by name alone needs no code") { client.status == .active }
        check(hellos.last?.resumeToken == token, "It is still the main Mac of the previous session")
        client.disconnect()
        ClientPreferences.saved = DiscoveredReceiver.name
        ClientPreferences.addresses = [PairingStore.receiverID: hardware]
        token = lastToken
        client.connectUsingSavedPreferences()
        await until("The name saved for that session leads back to it") { client.status == .active }
        check(hellos.last?.resumeToken == token, "It is continued instead of started over")
        client.disconnect()
        for (saved, announced, label) in [(DiscoveredReceiver.name, receiver, "Saved by name, announced with its identity"),
                                          (PairingStore.receiverID, byName, "Saved by identity, announced by name alone")] {
            ClientPreferences.saved = saved
            // As after reopening the app: no address is left from an earlier session.
            let reopened = ClientController(wakeWindow: 3, wakeInterval: 0.4)
            reopened.discovery.receivers = [announced]
            reopened.connectUsingSavedPreferences()
            await until("\(label): the main Mac is reached", seconds: 2) { reopened.status == .active }
            reopened.shutdown()
        }

        // 6. A main Mac which answers is awake: never hide its reason behind "waking".
        asleep = false; busyNext = true
        client.connect(to: receiver, pairingCode: "", quality: .quality)
        await until("Busy main Mac is reported immediately") { client.status == .error }
        check(client.statusMessage == "Another Mac is already connected." && !client.isWakingMainMac, "A refusal is shown as received")
        client.disconnect()
        // The request must outlast the connection timeout, or its expiry alone would
        // end these attempts and hide a refusal which is mistaken for sleep.
        PairingStore.revoked = true
        let revoked = ClientController(wakeWindow: 60, wakeInterval: 0.4)
        let absent = ClientController(wakeWindow: 60, wakeInterval: 0.4)
        revoked.connect(to: receiver, pairingCode: "", quality: .quality)
        let closed = NWEndpoint.hostPort(host: "127.0.0.1", port: 9)
        absent.connect(to: DiscoveredReceiver(endpoints: [closed], interface: nil, pairingIdentity: receiver.pairingIdentity),
                       pairingCode: "", quality: .quality)
        await until("Refusals below the app protocol are reported, not retried", seconds: 13) {
            revoked.status == .error && absent.status == .error
        }
        check(!revoked.isWakingMainMac && revoked.statusMessage.contains("no longer recognizes"), "A rejected credential is not mistaken for sleep")
        check(!absent.isWakingMainMac && absent.statusMessage.contains("DeskLink is open"), "A closed port is not mistaken for sleep")
        PairingStore.revoked = false
        revoked.shutdown(); absent.shutdown()
    }

    /// The cable is the saved choice; Wi-Fi only stands in for it. Both lead to the same
    /// listener here, so what tells them apart is what each connection asks for.
    @MainActor static func runRouteChecks() async {
        let here = [NWEndpoint.hostPort(host: "127.0.0.1", port: AppConstants.defaultPort)]
        let cable = DiscoveredReceiver(endpoints: here, interface: nil, pairingIdentity: PairingStore.receiverID, interfaceName: "bridge0")
        let wifi = DiscoveredReceiver(endpoints: here, interface: nil, pairingIdentity: PairingStore.receiverID, interfaceName: "en0", isSharedWiFi: true)
        let grace = 1.2, pulled = 1.6, settling = 0.4
        client = ClientController(wakeWindow: 4, wakeInterval: 0.4, sleepGrace: 0.2, cableGrace: grace,
                                  pulledCableGrace: pulled, cableSettling: settling)
        ClientPreferences.manual = false
        ClientPreferences.savedInterface = "bridge0"
        ClientPreferences.addresses = [PairingStore.receiverID: hardware]
        func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
        /// `stable`: this is how the network has been for a while.
        func list(_ receivers: [DiscoveredReceiver], stable: Bool = false) {
            client.discovery.lastChange = stable ? -.infinity : now()
            client.discovery.receivers = receivers
        }
        func overWiFi(_ hello: HelloMessage?) -> Bool { hello?.insteadOfCable == true && hello?.displayRequest.quality == .wifiLight }
        func overCable(_ hello: HelloMessage?) -> Bool { hello?.insteadOfCable == nil && hello?.displayRequest.quality == .quality }
        func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
        func move(for seconds: Double) async { for _ in 0..<Int(seconds * 10) { gesture(); await pause(0.1) } }
        /// The listener sees the connection which only asks whether the cable answers.
        func inUse(_ count: Int) -> Bool { client.status == .active && hellos.count == count }
        func active(_ label: String, seconds: Double = 6) async { await until(label, seconds: seconds) { client.status == .active } }

        // Three independent parts, which the script runs at the same time.
        var token: String?, count = 0, start = 0.0, attempts: [NWConnection] = []
        func cableIsPulled() async {
            // 1. Out of a session.
            list([wifi, cable], stable: true)
            client.connectUsingSavedPreferences()
            await active("With the cable plugged in, the session starts")
            check(overCable(hellos.last) && !client.usesWiFiInsteadOfCable, "The cable is used even though Wi-Fi is listed first")
            client.disconnect()
            let choices = ClientPreferences.choices
            list([wifi], stable: true)
            check(client.wifiInsteadOfSavedCable != nil, "The window can offer Wi-Fi while the cable is missing")
            announcesCamera = true; client.setCameraEnabled(true)
            client.connectUsingSavedPreferences()
            await active("Without the cable, the session starts at once over Wi-Fi", seconds: 0.8)
            check(overWiFi(hellos.last) && client.usesWiFiInsteadOfCable, "It uses the Wi-Fi profile and tells the main Mac")
            check(client.statusMessage.contains("Wi‑Fi") && ClientPreferences.choices == choices, "The state says so, and the saved choice is still the cable")
            await until("The dedicated screen says so too") { VideoDisplayController.notice?.contains("Using Wi‑Fi") == true }
            await until("The notice goes away by itself") { VideoDisplayController.notice == nil }
            check(client.status == .active, "The session goes on")
            host?.send(kind: .cameraStatus, payload: try! JSONEncoder.deskLink.encode(CameraStatus(wanted: true, message: "Pronta.")))
            await until("The camera turns on for an app of the main Mac") { CameraCapture.send != nil }
            check(CameraCapture.format == CameraFormat(quality: .wifiLight), "It follows the profile in use, not the one saved for the cable")
            announcesCamera = false; client.setCameraEnabled(false)
            client.disconnect()
            list([wifi, cable], stable: true)
            client.connectUsingSavedPreferences()
            await active("Plugged in again, the next session starts")
            check(overCable(hellos.last) && !client.usesWiFiInsteadOfCable && !client.statusMessage.contains("Wi‑Fi"), "The cable has priority again")

            // 2. The cable is pulled in the middle of a session.
            token = lastToken; count = hellos.count; start = now()
            list([wifi]); host?.cancel()
            await until("Pulling the cable releases local input") { client.status == .reconnecting && EventCapture.current?.isRunning == false }
            await active("The session goes on over Wi-Fi")
            check(now() - start >= pulled && hellos.count == count + 1, "Only after the cable had time to come back, and without trying its old addresses")
            check(overWiFi(hellos.last) && hellos.last?.resumeToken == token && hellos.last?.wake == nil, "It continues the same session and wakes nobody")
            count = hellos.count
            list([wifi, cable])
            await move(for: 1.8)
            check(inUse(count) && client.usesWiFiInsteadOfCable, "Plugging the cable in does not interrupt the hands in use")
            host?.cancel()
            await until("If that session drops, the cable is used again") { client.status == .active && hellos.count == count + 1 }
            check(overCable(hellos.last), "The saved choice was never replaced")
            count = hellos.count
            list([wifi]); host?.cancel()
            await until("A loose plug interrupts the session") { client.status == .reconnecting }
            await pause(0.5)
            list([wifi, cable])
            await until("It comes back within seconds") { client.status == .active }
            check(overCable(hellos.last) && hellos.count == count + 1, "And the session never leaves the cable")
            // It is still listed when the attempt begins, and nobody answers there any more.
            let silent = try! NWListener(using: .tcp)
            attempts = []
            silent.newConnectionHandler = { attempts.append($0); $0.start(queue: .main) }
            silent.start(queue: .main)
            await until("Silent address is ready") { (silent.port?.rawValue ?? 0) > 0 }
            list([wifi, DiscoveredReceiver(endpoints: [.hostPort(host: "127.0.0.1", port: silent.port!)], interface: nil,
                                           pairingIdentity: PairingStore.receiverID, interfaceName: "bridge0")])
            host?.cancel()
            await until("The attempt over the cable gets no answer") { !attempts.isEmpty }
            list([wifi])
            await active("Its removal ends that attempt early", seconds: 5)
            check(overWiFi(hellos.last), "Wi-Fi takes over")
            client.disconnect(); silent.cancel()
        }

        // The cable returns to a session which goes on over Wi-Fi.
        func startOverWiFi(_ label: String) async {
            client = ClientController(wakeWindow: 4, wakeInterval: 0.4, sleepGrace: 0.2, cableGrace: grace,
                                      pulledCableGrace: pulled, cableSettling: settling)
            list([wifi], stable: true)
            client.connectUsingSavedPreferences()
            await active("\(label): the session starts over Wi-Fi")
            check(overWiFi(hellos.last), "\(label): it is in the place of the cable")
            count = hellos.count; token = lastToken
        }
        func cableReturns() async {
            await startOverWiFi("Plugging in")
            EventCapture.current!.isButtonDown = true
            gesture(); list([wifi, cable])
            await pause(1.8)
            check(inUse(count), "A drag with the hand still is not interrupted")
            EventCapture.current!.isButtonDown = false
            let stops = (EventCapture.stops, VideoDisplayController.stops)
            holds = true; start = now()
            await until("With the hands still, the main Mac is asked for the session over the cable", seconds: 2) { hellos.count == count + 1 && answer != nil }
            check(overCable(hellos.last) && hellos.last?.resumeToken == token && hellos.last?.wake == nil, "It is the same session, with the profile of the cable")
            check(VideoDisplayController.notice?.contains("Cable connected") == true && !client.usesWiFiInsteadOfCable, "The screen says what is happening")
            received = []; gesture(); await pause(0.2)
            check(received.isEmpty && EventCapture.current?.isRunning == true && stops == (EventCapture.stops, VideoDisplayController.stops),
                  "What is typed meanwhile reaches neither Mac, and the screen of the companion never shows")
            holds = false; answer?(); answer = nil
            await active("The session goes on over the cable")
            check(client.quality == .quality && !client.statusMessage.contains("Wi‑Fi"), "The state names the cable again")
            await until("The screen announces the profile in use") { VideoDisplayController.notice?.contains("Back on the cable") == true }
            received = []; gesture()
            await until("Input reaches the main Mac again") { received.contains(.pointerMove) }
            await until("That notice goes away too") { VideoDisplayController.notice == nil }
            count = hellos.count
            list([wifi]); host?.cancel()
            await until("The cable fails again soon after, and Wi-Fi takes over once more") { inUse(count + 1) && overWiFi(hellos.last) }
            list([wifi, cable])
            await pause(settling * 6)
            check(inUse(count + 1), "A cable which keeps failing does not keep interrupting")
            await until("It is used after staying plugged in for longer") { inUse(count + 2) && overCable(hellos.last) }
            client.disconnect()

            await startOverWiFi("Listed but silent")
            attempts = []
            let mute = try! NWListener(using: .tcp)
            mute.newConnectionHandler = { attempts.append($0); $0.start(queue: .main) }
            mute.start(queue: .main)
            await until("Mute address is ready") { (mute.port?.rawValue ?? 0) > 0 }
            list([wifi, DiscoveredReceiver(endpoints: [.hostPort(host: "127.0.0.1", port: mute.port!)], interface: nil,
                                           pairingIdentity: PairingStore.receiverID, interfaceName: "bridge0")])
            await until("The cable is asked first") { !attempts.isEmpty }
            await pause(2.3)
            check(inUse(count) && client.usesWiFiInsteadOfCable, "Without an answer over the cable, the session stays on Wi-Fi")
            mute.cancel()
            let stranger = try! NWListener(using: NetworkSupport.tcpParameters(keys: [("trusted", Data(repeating: 0x22, count: 32))]))
            var visits = 0
            stranger.newConnectionHandler = { visits += 1; $0.start(queue: .main) }
            stranger.start(queue: .main)
            await until("Stranger is ready") { (stranger.port?.rawValue ?? 0) > 0 }
            client.disconnect()
            await startOverWiFi("Another Mac on the cable")
            list([wifi, DiscoveredReceiver(endpoints: [.hostPort(host: "127.0.0.1", port: stranger.port!)], interface: nil,
                                           pairingIdentity: PairingStore.receiverID, interfaceName: "bridge0")])
            await until("It is asked") { visits > 0 }
            await pause(0.5)
            check(inUse(count) && client.usesWiFiInsteadOfCable, "Without the pairing of this main Mac, the session never goes there")
            stranger.cancel(); client.disconnect()

            await startOverWiFi("Failing halfway")
            holds = true; list([wifi, cable])
            await until("The change begins") { answer != nil }
            holds = false; answer = nil; host?.cancel()
            await until("If the cable fails then, local input is released") { client.status == .reconnecting && EventCapture.current?.isRunning == false }
            await active("And the session recovers as usual")
            client.disconnect()

            await startOverWiFi("Pausing halfway")
            holds = true; list([wifi, cable])
            await until("The change begins again") { answer != nil }
            received = []; client.pauseInput()
            check(EventCapture.current?.isRunning == false && client.inputPaused, "The shortcut releases local input at once")
            holds = false; answer?(); answer = nil
            await active("The change ends")
            await pause(0.2)
            check(EventCapture.current?.isRunning == false && client.inputPaused && !received.contains(.suspendInput), "Local input stays released")
            client.disconnect()

            await startOverWiFi("Main Mac with its screens off")
            host?.send(kind: .powerState, payload: Data(RemotePowerState.displaysAsleep.rawValue.utf8))
            await until("The client knows") { client.remotePower == .displaysAsleep }
            list([wifi, cable]); await pause(1)
            check(hellos.count == count, "A resting main Mac is left alone")
            host?.send(kind: .powerState, payload: Data(RemotePowerState.awake.rawValue.utf8))
            await until("Once awake, the session returns to the cable") { inUse(count + 1) && overCable(hellos.last) }

            // Pulled, but the connection has not noticed yet.
            count = hellos.count
            list([wifi]); await pause(1.5)
            check(inUse(count), "Missing from the list alone, a cable which answers stays in use")
            list([wifi, cable], stable: true); client.disconnect()
            silentHeartbeat = true
            client.connectUsingSavedPreferences()
            await active("Cable session is ready to go silent")
            count = hellos.count; start = now(); list([wifi])
            await until("Missing and silent, it is given up at once", seconds: 2) { client.status == .reconnecting }
            silentHeartbeat = false
            await active("Wi-Fi takes over")
            check(overWiFi(hellos.last) && now() - start < 4, "In half the time of the heartbeat")
            client.disconnect()

            // What the window chooses.
            let before = ClientPreferences.choices
            list([wifi], stable: true)
            check(client.isInsteadOfSavedCable(wifi), "Choosing Wi-Fi without the cable is not a new choice of route")
            client.connect(to: wifi, pairingCode: "", quality: .wifiMinimum)
            await active("It connects with the profile chosen there")
            check(hellos.last?.insteadOfCable == true && hellos.last?.displayRequest.quality == .wifiMinimum && client.quality == .wifiMinimum
                  && ClientPreferences.choices == before && ClientPreferences.wifiChoice == .wifiMinimum, "The profile is remembered for Wi-Fi, and the cable is still the saved route")
            client.disconnect()
            list([wifi, cable], stable: true)
            check(!client.isInsteadOfSavedCable(wifi), "With the cable plugged in, choosing Wi-Fi is a choice")
            client.connect(to: wifi, pairingCode: "", quality: .wifiLight)
            await active("It is obeyed")
            count = hellos.count; await pause(1.5)
            check(inUse(count) && hellos.last?.insteadOfCable == nil && ClientPreferences.choices == before + 1, "And the cable does not take its place")
            client.disconnect()
        }

        func mainMacSleeps() async {
            client = ClientController(wakeWindow: 4, wakeInterval: 0.4, sleepGrace: 0.2, cableGrace: grace)

            // 3. Asleep, the main Mac is listed over Wi-Fi alone even with the cable plugged in.
            list([wifi], stable: true)
            asleep = true; wakeHellos = 0; wakeAfter = 2; count = hellos.count
            client.connectUsingSavedPreferences()
            await until("The sleeping main Mac is asked over Wi-Fi and answers that it is waking") { wakeHellos == 1 }
            check(overWiFi(hellos.last), "That request tells the main Mac about the missing cable")
            await pause(0.5)
            list([wifi, cable])
            await active("Its cable comes back as it wakes")
            check(overCable(hellos.last) && hellos.count == count + 2, "The session starts on the cable, not on Wi-Fi")
            client.disconnect()
            list([wifi], stable: true)
            asleep = true; wakeHellos = 0; wakeAfter = 2; count = hellos.count
            client.connectUsingSavedPreferences()
            await until("The main Mac is waking again") { wakeHellos == 1 }
            start = now()
            await active("Without a cable, the session starts over Wi-Fi")
            check(overWiFi(hellos.last) && now() - start >= grace && hellos.count == count + 2, "Once the cable had time to come back")

            // 4. The main Mac sleeps during a session.
            asleep = true; wakeAfter = .max; wakeHellos = 0
            await putMainMacToSleep("Over Wi-Fi")
            await pause(1); wakeAfter = 1; count = hellos.count
            gesture()
            await active("A gesture wakes it over Wi-Fi")
            check(overWiFi(hellos.last) && hellos.count == count + 1, "The old addresses of the cable do not hold up the wake")
            client.disconnect()
            list([wifi, cable], stable: true)
            client.connectUsingSavedPreferences()
            await active("Cable session is ready for the sleep test")
            await putMainMacToSleep("Over the cable")
            list([wifi], stable: true)
            await pause(1.7); wakeAfter = 1; count = hellos.count
            gesture()
            await active("A gesture wakes it over the cable")
            check(overCable(hellos.last) && hellos.count == count + 1, "Its known addresses answer before the cable is listed again")
            client.disconnect()

            // 5. What must never happen.
            asleep = false
            func refuses(_ label: String, _ receivers: [DiscoveredReceiver]) async {
                list(receivers, stable: true)
                // As after reopening the app: no address is left from an earlier session.
                let fresh = ClientController(wakeWindow: 1.2, wakeInterval: 0.4, cableGrace: 0)
                fresh.discovery.receivers = receivers
                let before = hellos.count
                fresh.connectUsingSavedPreferences()
                await until("\(label): it gives up") { fresh.status == .error }
                check(hellos.count == before && fresh.wifiInsteadOfSavedCable == nil, "\(label): nothing is sent")
                fresh.shutdown()
            }
            await refuses("Another main Mac on the same Wi-Fi", [DiscoveredReceiver(endpoints: here, interface: nil, pairingIdentity: "another-main-mac",
                                                                                 interfaceName: "en0", isSharedWiFi: true)])
            await refuses("Any route which is not the shared Wi-Fi", [DiscoveredReceiver(endpoints: here, interface: nil,
                                                                                         pairingIdentity: PairingStore.receiverID, interfaceName: "awdl0")])
            ClientPreferences.wifi = false
            await refuses("Turned off by the user", [wifi])
            ClientPreferences.wifi = true
            ClientPreferences.savedInterface = "en0"
            await refuses("Wi-Fi as the saved choice, with only the cable listed", [cable])
        }

        switch CommandLine.arguments.last {
        case "route-pulled": await cableIsPulled()
        case "route-returns": await cableReturns()
        default: await mainMacSleeps()
        }
        print("PASS: \(checks) client route checks; no packet sent, no physical capture or power change.")
        finish(0)
    }

    static func finish(_ code: Int32) {
        client?.shutdown(); host?.cancel(); listener?.cancel()
        UserDefaults.standard.removePersistentDomain(forName: ClientPreferences.suite)
        exit(code)
    }
}

enum AppConstants {
    /// Below the ports which macOS gives to outgoing connections, and another one in each process.
    static let defaultPort = NWEndpoint.Port(rawValue: UInt16(20_000 + getpid() % 25_000))!
    static let maximumFrameSize = 16 * 1_024 * 1_024
    static let protocolVersion = 7
    static let bonjourType = "_desklink-recovery-test._tcp"
}
