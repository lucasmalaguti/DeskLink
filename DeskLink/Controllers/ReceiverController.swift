import AppKit
import Combine
import CoreGraphics
import CryptoKit
import Foundation
import Network

final class ReceiverController: ObservableObject {
    enum Status: Equatable {
        case stopped
        case starting
        case listening
        case active
        case error
    }

    @Published private(set) var status: Status = .stopped
    @Published private(set) var statusMessage = "DeskLink is off on this Mac."
    @Published private(set) var pairingCode = noCode
    /// Too many wrong codes: nobody can pair until someone at this Mac asks for a new one.
    @Published private(set) var pairingPaused = false
    private static let noCode = "------"
    static let maximumWrongCodes = 5
    private static let wrongCodesKey = "wrongPairingCodes"
    /// Kept between launches, so that restarting this Mac gives nobody more guesses.
    private var wrongCodes: Int {
        get { defaults.integer(forKey: Self.wrongCodesKey) }
        set { defaults.set(newValue, forKey: Self.wrongCodesKey) }
    }
    private let defaults: UserDefaults
    private var pairings: [UUID: Pairing.MainMac] = [:]
    /// Connections which have already had their try.
    private var pairingTries = Set<UUID>()
    @Published private(set) var connectedDevice = ""
    /// Of the connected companion, when it can be updated together with this Mac.
    @Published private(set) var otherVersion: AppVersion?
    var onUpdateMessage: ((UpdateMessage) -> Void)?
    /// Why the other Mac has no image. Empty while all is well.
    @Published private(set) var videoProblem = ""
    /// What apps on this Mac call the microphone. Empty until its component is installed.
    @Published private(set) var microphoneName = ""
    @Published private(set) var microphoneMessage = "Checking…"
    @Published private(set) var microphoneMuted = false
    private let microphone = MicrophoneReceiver()
    @Published private(set) var cameraMessage = "Not shared. Turn on the camera in DeskLink on the companion Mac."
    private let camera = CameraReceiver()
    private var clientHasCamera = false
    private var activeClientID: String?
    private var activeResumeToken: String?
    private var intentionalDisconnects = Set<UUID>()
    private struct Reservation {
        let clientID: String
        let token: String
        let displayID: CGDirectDisplayID
        let request: DisplayRequest
    }
    private var reservation: Reservation?
    private var reservationTimeout: DispatchWorkItem?
    private let reservationDuration: TimeInterval

    private let queue = DispatchQueue.main
    private let power = SessionPower()
    private var receiverSecret = Data()
    private var authenticationTimeouts: [UUID: DispatchWorkItem] = [:]
    private let injector = EventInjector()
    private let virtualDisplayManager = VirtualDisplayManager()
    private let videoStreamer = VideoStreamer()
    private var resourcesTimer: Timer?
    private let resources = SessionResources()
    private var listener: NWListener?
    private let listenerRecovery = BonjourRecovery()
    private var listenerReady = false
    private var listenerError: String?
    private var advertisementMonitor: NWPathMonitor?
    private var peers: [UUID: PeerConnection] = [:]
    private var authenticatedPeerID: UUID?
    private var preparingPeerID: UUID?
    private var activeVideo: (displayID: CGDirectDisplayID, request: DisplayRequest, confirmsDelivery: Bool)?
    private var hostWasAsleep = false
    private var videoRecoveryWork: DispatchWorkItem?
    private var videoRecoveryAttempt = 0
    // Display services can lag behind wake, or behind the request to wake: macOS announces that
    // the screens are on only after refusing a monitor. A failure this soon is worth retrying.
    private var lastWake = -TimeInterval.infinity
    private var wokeRecently: Bool { ProcessInfo.processInfo.systemUptime - lastWake < 30 }

    var isActive: Bool { status == .active }

    init(reservationDuration: TimeInterval = 30, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.reservationDuration = max(0.5, reservationDuration)
        microphone.onStatus = { [weak self] state in
            guard let self else { return }
            self.microphoneMessage = state.message
            if let id = self.authenticatedPeerID, let peer = self.peers[id],
               let data = try? JSONEncoder.deskLink.encode(state) {
                peer.send(kind: .microphoneStatus, payload: data)
            }
        }
        camera.onStatus = { [weak self] state in
            guard let self else { return }
            if self.cameraMessage != state.message { self.cameraMessage = state.message }
            if self.clientHasCamera, let id = self.authenticatedPeerID, let peer = self.peers[id],
               let data = try? JSONEncoder.deskLink.encode(state) {
                peer.send(kind: .cameraStatus, payload: data)
            }
        }
        power.onChange = { [weak self] state in
            guard let self else { return }
            DeskLinkLogger.shared.info("Main Mac power state: \(state.rawValue).")
            if state == .awake { self.lastWake = ProcessInfo.processInfo.systemUptime }
            guard let id = self.authenticatedPeerID, let peer = self.peers[id] else { return }
            peer.send(kind: .powerState, payload: Data(state.rawValue.utf8))
            if state != .awake {
                self.microphone.stop()
                self.camera.stop()
                self.injector.releaseAll()
                self.power.endSession()
                self.cancelVideoRecovery()
                self.hostWasAsleep = true
                self.videoStreamer.stop()
                self.videoProblem = ""
            } else if state == .awake, self.hostWasAsleep, let video = self.activeVideo {
                self.microphone.start()
                self.hostWasAsleep = false
                self.videoStreamer.start(displayID: video.displayID, request: video.request, connection: peer,
                                         confirmsDelivery: video.confirmsDelivery)
            }
        }
        power.observe()
        videoStreamer.onStatus = { [weak self] _ in
            DispatchQueue.main.async {
                if self?.videoProblem.isEmpty == false { self?.videoProblem = "" }
            }
        }
        videoStreamer.onFailure = { [weak self] message in
            DispatchQueue.main.async {
                guard let self, self.authenticatedPeerID != nil else { return }
                self.videoProblem = message
                self.scheduleVideoRecovery()
            }
        }
    }

    /// Told whether the receiver should run, for the next launch. Quitting is neither.
    var onRunChoice: ((Bool) -> Void)?

    /// `automatically`: by the app itself, with perhaps nobody at this Mac.
    func start(automatically: Bool = false) {
        guard listener == nil, !listenerRecovery.isPending, authenticatedPeerID == nil else { return }
        onRunChoice?(true)
        listenerError = nil
        DeskLinkLogger.shared.info("Listening for companions on TCP port \(AppConstants.defaultPort.rawValue).")
        if automatically, wrongCodes >= Self.maximumWrongCodes { pausePairing() }
        else if automatically { showNewCode() }
        else { renewPairingCode() }
        status = .starting
        statusMessage = "Turning on…"
        videoProblem = ""

        do {
            receiverSecret = try PairingStore.receiverSecret()
            startListener()
        } catch {
            reportListenerFailure(error)
        }
    }

    /// Someone at this Mac asked for it. Also allows pairing again after too many wrong codes.
    func renewPairingCode() {
        wrongCodes = 0
        showNewCode()
    }

    private func showNewCode() {
        pairingPaused = false
        pairingCode = String(format: "%06d", Int.random(in: 0...999_999))
    }

    private func pausePairing() {
        pairingPaused = true
        pairingCode = Self.noCode
    }

    // Rebuild only the listening socket and advertisement, not the session.
    // The pairing code and TLS credentials belong to the user's start/stop cycle.
    private func startListener() {
        guard listener == nil else { return }
        do {
            let listener = try NWListener(
                using: NetworkSupport.tcpParameters(keys: [
                    ("pairing", Pairing.transportKey), ("trusted", receiverSecret)
                ]),
                on: AppConstants.defaultPort
            )
            self.listener = listener

            let computerName = Host.current().localizedName ?? "Mac"
            let serviceName = String("DeskLink – \(computerName)".prefix(55))
            listener.service = NWListener.Service(
                name: serviceName,
                type: AppConstants.bonjourType,
                txtRecord: NetworkSupport.bonjourTXTRecord()
            )

            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready:
                    self.listenerReady = true
                    self.listenerRecovery.cancel()
                    DeskLinkLogger.shared.info("Ready and announced with Bonjour.")
                    self.observeAdvertisementAddresses(for: listener)
                    self.showAvailability()
                case .waiting(let error):
                    self.listenerReady = false
                    self.showAvailability()
                    DeskLinkLogger.shared.warning("Waiting for the network: \(error.localizedDescription)")
                case .failed(let error):
                    self.handleListenerFailure(error)
                case .cancelled:
                    self.handleListenerFailure(.posix(.ECANCELED))
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self, weak listener] nwConnection in
                guard let self, let listener, self.listener === listener else { nwConnection.cancel(); return }
                self.accept(nwConnection)
            }
            listener.start(queue: queue)
        } catch {
            reportListenerFailure(error)
        }
    }

    /// Announce the receiver again after a change in the network options.
    func restartAdvertising() {
        guard listener != nil, authenticatedPeerID == nil, preparingPeerID == nil else { return }
        detachListener()
        _ = listenerRecovery.schedule { [weak self] in self?.startListener() } // The port needs a moment.
        showAvailability()
    }

    func stop() {
        guard status != .active else { return }
        onRunChoice?(false)
        discardReservation()
        microphone.stop()
        camera.stop()
        DeskLinkLogger.shared.info("Turned off by the user.")
        stopSamplingResources()
        stopListener()
        authenticationTimeouts.values.forEach { $0.cancel() }
        authenticationTimeouts.removeAll()
        peers.values.forEach { $0.cancel() }
        peers.removeAll()
        pairings.removeAll()
        pairingTries.removeAll()
        authenticatedPeerID = nil
        preparingPeerID = nil
        activeVideo = nil
        hostWasAsleep = false
        cancelVideoRecovery()
        power.endSession()
        injector.releaseAll()
        videoStreamer.stop()
        virtualDisplayManager.destroy()
        status = .stopped
        statusMessage = "DeskLink is off on this Mac."
        pairingCode = Self.noCode
        pairingPaused = false
    }

    func shutdown() {
        discardReservation()
        microphone.stop()
        camera.stop()
        DeskLinkLogger.shared.info("Main Mac shutting down.")
        stopSamplingResources()
        stopListener()
        peers.values.forEach { $0.cancel() }
        peers.removeAll()
        pairings.removeAll()
        pairingTries.removeAll()
        authenticatedPeerID = nil
        preparingPeerID = nil
        activeVideo = nil
        hostWasAsleep = false
        cancelVideoRecovery()
        power.endSession()
        authenticationTimeouts.values.forEach { $0.cancel() }
        authenticationTimeouts.removeAll()
        injector.releaseAll()
        videoStreamer.stop()
        virtualDisplayManager.destroy()
    }

    func disconnect() {
        discardReservation()
        guard let id = authenticatedPeerID, let peer = peers[id] else { return }
        intentionalDisconnects.insert(id)
        microphone.stop()
        camera.stop()
        injector.releaseAll()
        peer.sendAndFinish(kind: .goodbye)
    }

    func send(_ message: UpdateMessage) {
        guard otherVersion != nil, let id = authenticatedPeerID, let peer = peers[id],
              let data = try? JSONEncoder.deskLink.encode(message) else { return }
        peer.send(kind: .update, payload: data)
    }

    func forgetPairings() {
        shutdown()
        PairingStore.forgetClients()
        start()
    }

    func recoverCursor() { injector.recoverCursor(force: true) }

    func refreshMicrophoneDeviceStatus() {
        microphoneName = MicrophoneReceiver.deviceName() ?? ""
        guard !isActive else { return }
        microphoneMessage = microphoneName.isEmpty
            ? "Not installed. If you've just installed it, restart this Mac."
            : "Ready. Apps on this Mac can use “\(microphoneName)” during a session."
        DeskLinkLogger.shared.info("Virtual microphone: \(microphoneName.isEmpty ? "not loaded" : microphoneName).")
    }

    /// After a click on this Mac: the permission or the virtual camera may have changed.
    func refreshCamera() { camera.recheck() }

    func openCameraSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") else { return }
        NSWorkspace.shared.open(url)
    }

    func setMicrophoneMuted(_ muted: Bool) {
        microphoneMuted = muted
        microphone.setMuted(muted)
    }

    private func observeAdvertisementAddresses(for listener: NWListener) {
        guard advertisementMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self, weak listener] _ in
            guard let self, let listener, self.listener === listener,
                  var service = listener.service else { return }
            let record = NetworkSupport.bonjourTXTRecord()
            guard service.txtRecordObject != record else { return }
            service.txtRecordObject = record
            listener.service = service
            DeskLinkLogger.shared.info("Bonjour addresses updated after a network change.")
        }
        advertisementMonitor = monitor
        monitor.start(queue: queue)
    }

    private func stopAdvertisementMonitor() {
        advertisementMonitor?.cancel()
        advertisementMonitor = nil
    }

    private func accept(_ nwConnection: NWConnection) {
        guard peers.count < 8 else { nwConnection.cancel(); return }
        DeskLinkLogger.shared.info("Connection received from \(nwConnection.endpoint.debugDescription).")
        let peer = PeerConnection(acceptedConnection: nwConnection, queue: queue)
        peers[peer.id] = peer
        let timeout = DispatchWorkItem { [weak self, weak peer] in
            guard let self, let peer, self.authenticatedPeerID != peer.id else { return }
            DeskLinkLogger.shared.warning("Pairing timed out for \(peer.endpoint.debugDescription).")
            peer.cancel()
        }
        authenticationTimeouts[peer.id] = timeout
        queue.asyncAfter(deadline: .now() + 10, execute: timeout)

        peer.onFrame = { [weak self, weak peer] frame in
            guard let self, let peer else { return }
            self.handle(frame: frame, from: peer)
        }
        peer.onStateChange = { [weak self, weak peer] state in
            guard let self, let peer else { return }
            switch state {
            case .failed(let message):
                DeskLinkLogger.shared.warning("Connection from \(peer.endpoint.debugDescription) failed: \(message)")
                self.remove(peer)
            case .cancelled:
                if peer.remoteClosed && self.peers[peer.id] != nil {
                    DeskLinkLogger.shared.info("Connection from \(peer.endpoint.debugDescription) closed by the other Mac.")
                }
                self.remove(peer)
            case .waiting(let message):
                DeskLinkLogger.shared.warning(
                    "Incoming connection waiting for a route: \(message)"
                )
            default:
                break
            }
        }
        peer.start()
    }

    private func handle(frame: WireFrame, from peer: PeerConnection) {
        if frame.kind == .hello {
            authenticate(peer, payload: frame.payload)
            return
        }
        if frame.kind == .pairingStart || frame.kind == .pairingConfirmation {
            pair(peer, frame: frame)
            return
        }

        guard authenticatedPeerID == peer.id else {
            peer.sendAndFinish(kind: .error, payload: Data("Pairing is required.".utf8))
            return
        }

        switch frame.kind {
        case .microphone:
            if power.state == .awake { microphone.receive(frame.payload) }
        case .cameraOffer:
            // It is offered again after sleep: never answer for a Mac whose screens are off.
            let offer = try? JSONDecoder.deskLink.decode(CameraOffer.self, from: frame.payload)
            camera.setOffered(offer?.available == true && power.state == .awake)
        case .cameraFrame:
            camera.receive(frame.payload) { [weak peer] in peer?.send(kind: .cameraReceived) }
        case .inputEvent:
            guard power.state == .awake,
                  CGEvent(withDataAllocator: nil, data: frame.payload as CFData) != nil else { return }
            power.userActivity()
            injector.post(flattenedEvent: frame.payload)
        case .pointerMove:
            if power.state == .awake, let pointerMove = PointerMoveMessage(data: frame.payload) {
                power.userActivity()
                injector.post(pointerMove: pointerMove)
            }
        case .scroll:
            if power.state == .awake, let scroll = ScrollMessage(data: frame.payload) {
                power.userActivity()
                injector.post(scroll: scroll)
            }
        case .dragDiagnostic:
            if let summary = String(data: frame.payload, encoding: .utf8) {
                DeskLinkLogger.shared.info(
                    "Drag diagnostics received — \(summary)"
                )
            }
        case .videoReceived:
            videoStreamer.frameDelivered()
        case .videoKeyFrameRequest:
            videoStreamer.requestKeyFrame()
        case .update:
            if let message = try? JSONDecoder.deskLink.decode(UpdateMessage.self, from: frame.payload) { onUpdateMessage?(message) }
        case .suspendInput:
            microphone.receive(MicrophonePacket(sequence: 0, samples: []).encoded)
            injector.releaseAll()
            power.endSession()
        case .wake:
            power.userActivity(force: true)
            injector.recoverCursor()
            if power.state == .awake { peer.send(kind: .powerState, payload: Data(RemotePowerState.awake.rawValue.utf8)) }
        case .releaseAll, .goodbye:
            intentionalDisconnects.insert(peer.id)
            microphone.stop()
            camera.stop()
            injector.releaseAll()
            peer.cancel()
        default:
            break
        }
    }

    private func pair(_ peer: PeerConnection, frame: WireFrame) {
        guard authenticatedPeerID != peer.id else { return }
        let current = pairings.removeValue(forKey: peer.id)
        guard !pairingPaused, pairingCode != Self.noCode else {
            refusePairing(peer, .paused)
            return
        }
        guard authenticatedPeerID == nil, preparingPeerID == nil else {
            refusePairing(peer, .busy)
            return
        }
        do {
            if frame.kind == .pairingStart {
                guard pairingTries.insert(peer.id).inserted else { throw CPace.InvalidShare() }
                let start = try JSONDecoder.deskLink.decode(Pairing.Start.self, from: frame.payload)
                guard start.protocolVersion == AppConstants.protocolVersion else {
                    DeskLinkLogger.shared.warning(
                        "Pairing refused: remote protocol \(start.protocolVersion), local \(AppConstants.protocolVersion)."
                    )
                    refusePairing(peer, .incompatible)
                    return
                }
                let pairing = try Pairing.MainMac(code: pairingCode, id: PairingStore.receiverID, start: start)
                let reply = try JSONEncoder.deskLink.encode(pairing.reply)
                pairings[peer.id] = pairing
                peer.send(kind: .pairingReply, payload: reply)
                return
            }
            guard let current else { throw CPace.InvalidShare() }
            let confirmation = try JSONDecoder.deskLink.decode(Pairing.Confirmation.self, from: frame.payload)
            // Someone else may have used or exhausted this code in the meantime.
            guard current.code == pairingCode, current.accepts(confirmation) else {
                wrongCodes += 1
                if wrongCodes >= Self.maximumWrongCodes { pausePairing() }
                DeskLinkLogger.shared.warning("Pairing refused: wrong code (\(wrongCodes) of \(Self.maximumWrongCodes)).\(pairingPaused ? " Pairing is paused until someone asks for a new code here." : "")")
                refusePairing(peer, pairingPaused ? .paused : .wrongCode)
                return
            }
            let result = try JSONEncoder.deskLink.encode(current.result(delivering: receiverSecret))
            renewPairingCode()
            DeskLinkLogger.shared.info("A new companion was paired; its code can't be used again.")
            peer.sendAndFinish(kind: .pairingResult, payload: result)
        } catch {
            DeskLinkLogger.shared.warning("Pairing refused: invalid message.")
            peer.cancel()
        }
    }

    private func refusePairing(_ peer: PeerConnection, _ refusal: Pairing.Refusal) {
        peer.sendAndFinish(kind: .pairingRefused, payload: Data(refusal.rawValue.utf8))
    }

    private func authenticate(_ peer: PeerConnection, payload: Data) {
        guard let hello = try? JSONDecoder.deskLink.decode(HelloMessage.self, from: payload) else {
            DeskLinkLogger.shared.warning("Pairing refused: invalid first message.")
            reject(peer, message: "Invalid connection request.")
            return
        }
        guard hello.protocolVersion == AppConstants.protocolVersion else {
            DeskLinkLogger.shared.warning(
                "Pairing refused: remote protocol \(hello.protocolVersion), local \(AppConstants.protocolVersion)."
            )
            reject(peer, message: "The two Macs have incompatible versions of DeskLink. Update both.")
            return
        }
        // Digests are compared in constant time.
        guard let secret = hello.trustedSecret, !receiverSecret.isEmpty,
              SHA256.hash(data: secret) == SHA256.hash(data: receiverSecret) else {
            DeskLinkLogger.shared.warning("Connection refused: no valid key.")
            reject(peer, message: "The main Mac no longer recognizes this one. Enter its current pairing code.")
            return
        }

        // A credential + per-session resume token can replace a half-open
        // connection belonging to this same client, never another paired Mac.
        if let active = authenticatedPeerID, let old = peers[active],
           hello.clientID == activeClientID, let token = hello.resumeToken,
           token == activeResumeToken {
            remove(old)
            old.cancel()
        }
        guard authenticatedPeerID == nil, preparingPeerID == nil else {
            reject(peer, message: "Another Mac is already connected.", retryable: true)
            return
        }
        if let reserved = reservation {
            // The token lives only in memory: without one, the same paired Mac has
            // opened its app again. An outdated token or another Mac still waits.
            guard hello.clientID == reserved.clientID,
                  hello.resumeToken == nil || hello.resumeToken == reserved.token else {
                DeskLinkLogger.shared.info("Connection postponed: the display is reserved for the previous companion.")
                reject(peer, message: "Waiting up to 30 seconds for the previous companion to reconnect.", retryable: true)
                return
            }
        }
        // A network packet only causes a dark wake: screens stay off and the Mac soon
        // sleeps again. Declaring user activity completes it, exactly like a local key.
        // Only for an authenticated client whose user asked for it.
        let waking = hello.wake == true && power.state != .awake
        if waking {
            DeskLinkLogger.shared.info("Wake requested by \(hello.deviceName); current state \(power.state.rawValue).")
            power.userActivity(force: true)
            lastWake = ProcessInfo.processInfo.systemUptime
            if hello.insteadOfCable == true {
                DeskLinkLogger.shared.info("Wi‑Fi connection postponed: the cable may reappear now that this Mac is waking.")
                reject(peer, message: "The main Mac is waking.", retryable: true, waking: true)
                return
            }
        }
        if let reserved = reservation, hello.displayRequest == reserved.request {
            reservationTimeout?.cancel(); reservationTimeout = nil; reservation = nil
            completeAuthentication(peer, hello: hello, request: reserved.request, displayID: reserved.displayID)
            return
        }
        // WindowServer may refuse a new display during a dark wake; a reserved one is fine.
        guard power.state != .systemAsleep else {
            DeskLinkLogger.shared.info("Connection postponed: this Mac is asleep; no virtual display created.")
            reject(peer, message: waking ? "The main Mac is waking."
                   : "The main Mac is asleep. Wake it and try again.",
                   retryable: true, waking: waking)
            return
        }
        discardReservation()

        preparingPeerID = peer.id
        statusMessage = "Preparing the display on \(hello.deviceName)…"
        prepareDisplay(for: hello.displayRequest, peer: peer, hello: hello)
    }

    private func prepareDisplay(for request: DisplayRequest, peer: PeerConnection, hello: HelloMessage) {
        virtualDisplayManager.create(for: request) { [weak self, weak peer] result in
            guard let self, let peer, self.preparingPeerID == peer.id,
                  self.peers[peer.id] === peer else { return }
            if case .failure(let error) = result, request.isSharp, !self.wokeRecently, self.power.state == .awake {
                DeskLinkLogger.shared.warning("High-density display unavailable (\(error.localizedDescription)); using the ordinary one.")
                self.prepareDisplay(for: request.withoutSharpness, peer: peer, hello: hello)
                return
            }
            self.preparingPeerID = nil
            switch result {
            case .success(let displayID):
                self.completeAuthentication(peer, hello: hello, request: request, displayID: displayID)
            case .failure(let error):
                let waking = self.wokeRecently
                if waking {
                    DeskLinkLogger.shared.warning("Virtual display not available yet while waking (\(error.localizedDescription)); the companion will try again.")
                } else {
                    DeskLinkLogger.shared.error("Could not create the virtual display: \(error.localizedDescription)")
                }
                self.statusMessage = "The display couldn't be prepared. Waiting for a new connection."
                self.reject(peer, message: waking ? "The main Mac is waking." : error.localizedDescription,
                            retryable: waking || self.power.state != .awake, waking: waking)
            }
        }
    }

    private func completeAuthentication(_ peer: PeerConnection, hello: HelloMessage, request: DisplayRequest,
                                        displayID: CGDirectDisplayID) {
        DeskLinkLogger.shared.info("Pairing accepted for \(hello.deviceName).")
        authenticatedPeerID = peer.id
        peer.trust()
        activeClientID = hello.clientID
        activeResumeToken = hello.clientID == nil ? nil : UUID().uuidString
        let confirmsDelivery = hello.videoReceipts == true
        activeVideo = (displayID, request, confirmsDelivery)
        clientHasCamera = hello.camera == true
        otherVersion = hello.appVersion.flatMap(AppVersion.init)
        cancelVideoRecovery()
        authenticationTimeouts.removeValue(forKey: peer.id)?.cancel()
        let wakeAddresses = WakeOnLAN.hardwareAddresses()
        if wakeAddresses.isEmpty {
            DeskLinkLogger.shared.warning("No hardware address available: the companion can't wake this Mac over the network.")
        } else {
            DeskLinkLogger.shared.info("Network wake: \(wakeAddresses.count) hardware address(es) sent to the companion.")
        }
        let response = HelloAcknowledgement(accepted: true, message: "Paired.",
            receiverID: PairingStore.receiverID, trustedSecret: receiverSecret,
            wakeAddresses: wakeAddresses, resumeToken: activeResumeToken,
            microphoneSupported: true, videoReceipts: true, camera: true,
            appVersion: AppVersion.current?.description)
        if let data = try? JSONEncoder.deskLink.encode(response) {
            peer.send(kind: .helloAcknowledgement, payload: data)
            peer.send(kind: .powerState, payload: Data(power.state.rawValue.utf8))
        }
        if power.state == .awake {
            microphone.start()
            videoStreamer.start(displayID: displayID, request: request, connection: peer,
                                confirmsDelivery: confirmsDelivery)
        } else {
            hostWasAsleep = true
        }
        peer.enableHeartbeat()

        DispatchQueue.main.async {
            guard self.authenticatedPeerID == peer.id else { return }
            self.connectedDevice = hello.deviceName
            self.status = .active
            self.statusMessage = "\(hello.deviceName) is working as an extra display, keyboard, and trackpad."
            self.videoProblem = ""
            self.startSamplingResources()
        }
    }

    private func reject(_ peer: PeerConnection, message: String, retryable: Bool = false, waking: Bool = false) {
        let response = HelloAcknowledgement(accepted: false, message: message, retryable: retryable,
                                            waking: waking ? true : nil)
        let data = (try? JSONEncoder.deskLink.encode(response)) ?? Data()
        peer.sendAndFinish(kind: .helloAcknowledgement, payload: data)
    }

    private func remove(_ peer: PeerConnection) {
        authenticationTimeouts.removeValue(forKey: peer.id)?.cancel()
        let wasAuthenticated = authenticatedPeerID == peer.id
        let intentional = intentionalDisconnects.remove(peer.id) != nil
        peers.removeValue(forKey: peer.id)
        pairings.removeValue(forKey: peer.id)
        pairingTries.remove(peer.id)
        if preparingPeerID == peer.id {
            preparingPeerID = nil
            virtualDisplayManager.destroy()
            showAvailability()
        }

        guard wasAuthenticated else { return }
        DeskLinkLogger.shared.info("Session ended; releasing remote input.")
        authenticatedPeerID = nil
        microphone.stop()
        camera.stop()
        if !intentional, let id = activeClientID, let token = activeResumeToken, let video = activeVideo {
            reservation = Reservation(clientID: id, token: token, displayID: video.displayID, request: video.request)
            reservationTimeout?.cancel()
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, self.reservation?.token == token else { return }
                self.discardReservation()
                if self.listenerReady {
                    self.statusMessage = "The companion didn't come back within 30 seconds, so its display was removed."
                }
            }
            reservationTimeout = timeout
            queue.asyncAfter(deadline: .now() + reservationDuration, execute: timeout)
            DeskLinkLogger.shared.info("Display kept for up to 30 seconds so the same companion can reconnect.")
        }
        activeClientID = nil; activeResumeToken = nil
        activeVideo = nil
        hostWasAsleep = false
        cancelVideoRecovery()
        power.endSession()
        injector.releaseAll()
        videoStreamer.stop()
        if reservation == nil { virtualDisplayManager.destroy() }
        stopSamplingResources()
        connectedDevice = ""
        otherVersion = nil
        videoProblem = ""
        showAvailability()
    }

    private func discardReservation() {
        reservationTimeout?.cancel(); reservationTimeout = nil
        if reservation != nil { reservation = nil; virtualDisplayManager.destroy() }
    }

    private func cancelVideoRecovery() {
        videoRecoveryWork?.cancel()
        videoRecoveryWork = nil
        videoRecoveryAttempt = 0
    }

    private func scheduleVideoRecovery() {
        guard power.state == .awake, let peerID = authenticatedPeerID,
              let video = activeVideo, videoRecoveryWork == nil else { return }
        guard videoRecoveryAttempt < 3 else {
            DeskLinkLogger.shared.warning("Video recovery gave up after three attempts; input still works.")
            return
        }
        videoRecoveryAttempt += 1
        let delay = Double(videoRecoveryAttempt) // Display services can lag behind wake.
        DeskLinkLogger.shared.info("Recovering video after an interruption; attempt \(videoRecoveryAttempt) in \(Int(delay)) s.")
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.videoRecoveryWork = nil
            guard self.authenticatedPeerID == peerID, self.power.state == .awake,
                  self.activeVideo?.displayID == video.displayID,
                  let peer = self.peers[peerID] else { return }
            self.videoStreamer.start(displayID: video.displayID, request: video.request, connection: peer,
                                     confirmsDelivery: video.confirmsDelivery)
        }
        videoRecoveryWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func stopListener() {
        listenerRecovery.cancel()
        listenerError = nil
        detachListener()
    }

    private func detachListener() {
        stopAdvertisementMonitor()
        let old = listener
        listener = nil
        listenerReady = false
        old?.cancel()
    }

    func handleListenerFailure(_ error: NWError) {
        guard listener != nil else { return }
        detachListener()
        reportListenerFailure(error)
    }

    private func reportListenerFailure(_ error: Error) {
        let message = error.localizedDescription
        if let networkError = error as? NWError, BonjourRecovery.isTransient(networkError) {
            let delay = listenerRecovery.schedule { [weak self] in self?.startListener() }
            DeskLinkLogger.shared.warning("Listener unavailable: \(message). Trying again in \(delay) s.")
        } else {
            listenerError = message
            DeskLinkLogger.shared.error("Listener failed: \(message)")
        }
        showAvailability()
    }

    private func showAvailability() {
        guard authenticatedPeerID == nil, preparingPeerID == nil else { return }
        if listenerReady {
            status = .listening
            statusMessage = "Waiting for your companion Mac."
        } else if let listenerError {
            status = .error
            statusMessage = listenerError
        } else if listenerRecovery.isPending || listener != nil {
            status = .starting
            statusMessage = "Waiting for the network. DeskLink will be ready as soon as it's back."
        } else {
            status = .stopped
            statusMessage = "DeskLink is off on this Mac."
        }
    }

    private func startSamplingResources() {
        stopSamplingResources()
        resources.start(role: "main")
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.resources.sampleIfDue() }
        resourcesTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopSamplingResources() {
        resources.stop()
        resourcesTimer?.invalidate()
        resourcesTimer = nil
    }
}
