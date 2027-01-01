import AppKit
import AVFoundation
import Combine
import CoreGraphics
import Foundation
import Network

final class ClientController: ObservableObject {
    enum Status: Equatable {
        case idle
        case connecting
        case waitingForApproval
        case active
        case sleeping
        case reconnecting
        case error
    }

    @Published private(set) var status: Status = .idle { didSet { if status != oldValue { updateCamera() } } }
    @Published private(set) var statusMessage = "Choose your main Mac."
    @Published private(set) var connectionPath = ""
    var receivedVideoFrameCount: Int { videoFrameCounter.value }
    @Published private(set) var videoErrorMessage = ""
    @Published private(set) var inputPaused = false { didSet { if inputPaused != oldValue { updateCamera() } } }
    @Published private(set) var pairingMessage = ""
    /// Changes when a code brought its key, even if no session followed: the code is spent.
    @Published private(set) var completedPairings = 0
    /// Of the connected main Mac, when it can be updated together with this one.
    private(set) var otherVersion: AppVersion?
    var onUpdateMessage: ((UpdateMessage) -> Void)?
    @Published private(set) var remotePower: RemotePowerState = .awake { didSet { if remotePower != oldValue { updateCamera() } } }
    @Published private(set) var microphoneEnabled = UserDefaults.standard.bool(forKey: "desklinkMicrophoneEnabled")
    @Published private(set) var microphoneMuted = false
    @Published private(set) var microphoneMessage = "Microphone off."
    @Published private(set) var microphonePermission = AVAuthorizationStatus.notDetermined
    private let microphone = MicrophoneCapture()
    private var receiverMicrophoneAvailable = false
    private var microphoneSessionRequested = false
    @Published private(set) var cameraEnabled = UserDefaults.standard.bool(forKey: "desklinkCameraEnabled")
    @Published private(set) var cameraInUse = false
    @Published private(set) var cameraMessage = "Camera off."
    @Published private(set) var cameraPermission = AVAuthorizationStatus.notDetermined
    private let camera = CameraCapture()
    private var mainMacHasCamera = false
    /// What the main Mac last said, and what it was last told in this connection.
    private var cameraStatus: CameraStatus?
    private var cameraOffer: CameraOffer?
    private var cameraProblem = ""
    private var recovery = ConnectionRecovery()
    private var resumeToken: String?
    /// The connected main Mac waits for our receipts instead of queueing old images.
    private var confirmsVideo = false

    let discovery = ReceiverDiscovery()

    private var connection: PeerConnection?
    private let capture = EventCapture()
    private let videoFrameCounter = EventCounter()
    private let videoDisplay = VideoDisplayController()
    private var resourcesTimer: Timer?
    private let resources = SessionResources()
    private var connectionTimeout: DispatchWorkItem?
    private var endingByEscapeChord = false
    private var lastConnectionWaitReason = ""
    private let power = SessionPower()
    private var pairingAlias = ""
    private var wakeAddresses: [String] = []
    private var lastWakeAttempt: TimeInterval = 0
    /// A connection the user asked for found the main Mac asleep. No session exists
    /// yet, so local input stays free while the wake request is repeated.
    @Published private(set) var isWakingMainMac = false
    // One user gesture buys a bounded period of repeated requests: a single UDP
    // packet can be lost, and the main Mac may doze off again before we reach it.
    private let wakeWindow: TimeInterval
    private let wakeInterval: TimeInterval
    /// The hand which just put the main Mac to sleep is still on the trackpad.
    private let sleepGrace: TimeInterval
    private var remoteSleepStarted = -TimeInterval.infinity
    private var wakeDeadline: TimeInterval = 0
    private var wakeTimer: Timer?
    private var wakeUnanswered = false
    private var wakeRequested: Bool { wakeTimer != nil }
    private var reconnectWork: DispatchWorkItem?
    private struct Route {
        let endpoints: [NWEndpoint] // Empty while a sleeping main Mac is not announced yet.
        let interface: NWInterface?
        let interfaceName: String?
        let quality: VideoQualityProfile
        let alias: String
    }
    private var lastRoute: Route?
    /// Wi-Fi took the place of the saved cable in the current or last connection. The
    /// saved choice stays the cable, which is preferred again in the next one.
    private(set) var usesWiFiInsteadOfCable = false
    /// What this session really uses, which is not always what the window has saved.
    @Published private(set) var quality = VideoQualityProfile.balanced
    /// The cable of a waking main Mac comes back within seconds.
    private let cableGrace: TimeInterval
    /// Pulled from an awake main Mac: only a loose plug may bring it back, and then the
    /// session returns to it anyway.
    private let pulledCableGrace: TimeInterval
    /// Plugged in for this long, and with the hands still, before the session returns to it.
    private let cableSettling: TimeInterval
    private var cableReturn: DispatchWorkItem?
    private var cableDueSince: TimeInterval?
    private var cableProbe: PeerConnection?
    private var lastCableReturn = -TimeInterval.infinity
    private var lastInput = -TimeInterval.infinity
    /// Between the two connections: the screen and the keyboard stay with the session.
    private var isReturningToCable = false
    /// Asleep, the main Mac is listed over Wi-Fi alone, even with the cable plugged in.
    private var wakingSince: TimeInterval?
    private var routes: AnyCancellable?
    private var pointerRecovery = PointerRecoveryThrottle()
    private let videoNoticeDelay: TimeInterval
    private var videoNoticeWork: DispatchWorkItem?
    private var videoNoticeShown = false

    private static let wakingMessage = "Waking the main Mac… ⌘⌥⇧X cancels."
    private static let unansweredMessage = "The main Mac didn't respond. Press a key or click to try again. ⌘⌥⇧X ends the session."
    private var wakeFailureMessage: String {
        "The main Mac didn't wake within \(Int(wakeWindow)) seconds. Check that both Macs are on the same network, that “Wake for network access” is turned on in the main Mac's System Settings, and that DeskLink was on there."
    }

    var isActive: Bool { status == .active || status == .sleeping }
    var isBusy: Bool { status == .connecting || status == .waitingForApproval || status == .reconnecting || isActive }
    var isInputCaptured: Bool { capture.isRunning }

    init(wakeWindow: TimeInterval = 60, wakeInterval: TimeInterval = 3, sleepGrace: TimeInterval = 3,
         videoNoticeDelay: TimeInterval = 2.5, cableGrace: TimeInterval = 5,
         pulledCableGrace: TimeInterval = 1.5, cableSettling: TimeInterval = 1.5) {
        self.cableGrace = cableGrace
        self.pulledCableGrace = pulledCableGrace
        self.cableSettling = cableSettling
        self.videoNoticeDelay = videoNoticeDelay
        self.sleepGrace = sleepGrace
        self.wakeWindow = wakeWindow
        self.wakeInterval = wakeInterval
        routes = discovery.$receivers.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.routesChanged() }
        microphone.onStatus = { [weak self] text in
            self?.microphoneMessage = text
            DeskLinkLogger.shared.info("Microphone: \(text)")
        }
        refreshMicrophonePermission()
        camera.onProblem = { [weak self] text in
            self?.cameraProblem = text
            self?.updateCamera()
        }
        refreshCameraPermission()
        updateCamera()
        videoDisplay.onFailure = { [weak self] message in
            self?.videoErrorMessage = message
        }
        videoDisplay.onNeedsKeyFrame = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.confirmsVideo else { return }
                self.connection?.send(kind: .videoKeyFrameRequest)
            }
        }
        videoDisplay.onPresented = { [weak self] in self?.capture.reassertRelativePointerMode() }
        videoDisplay.onCursorReappeared = { [weak self] in self?.recoverLocalPointer("visible") }
        capture.onPointerDrift = { [weak self] in
            DispatchQueue.main.async { self?.recoverLocalPointer("moving") }
        }
        power.onChange = { [weak self] state in
            guard let self, self.isBusy, !self.inputPaused else { return }
            DeskLinkLogger.shared.info("Local power state: \(state.rawValue).")
            if state == .awake, self.remotePower != .awake, self.acceptsWakeGesture {
                // macOS may consume the very first wake keystroke before our event tap.
                self.wakeMainMac()
            }
        }
        power.observe()
    }

    func startDiscovery() {
        discovery.start()
    }

    /// Search again after a change in the network options.
    func restartDiscovery() {
        guard !isBusy else { return }
        discovery.stop()
        discovery.start()
    }

    func reportConnectionError(_ message: String) {
        guard !isBusy else { return }
        setError(message)
    }

    func connect(
        to receiver: DiscoveredReceiver,
        pairingCode: String,
        quality: VideoQualityProfile
    ) {
        guard !isBusy else { return }
        let preferences = ClientPreferences()
        preferences.defaults.set(false, forKey: "useManualHost")
        if !pairingCode.contains(where: \.isNumber), isInsteadOfSavedCable(receiver) {
            preferences.rememberQuality(quality, overWiFi: true)
            connect(over: receiver, insteadOf: savedRoute(preferences), quality: quality)
            return
        }
        preferences.rememberReceiver(identity: receiver.pairingIdentity, interfaceName: receiver.interfaceName, isWiFi: receiver.isWiFi)
        preferences.rememberQuality(quality, overWiFi: receiver.isWiFi)
        connect(
            endpoints: receiver.endpoints,
            pairingCode: pairingCode,
            requiredInterface: receiver.interface,
            interfaceName: receiver.interfaceName,
            quality: quality,
            alias: receiver.pairingIdentity
        )
    }

    func connect(host: String, pairingCode: String, quality: VideoQualityProfile) {
        guard !isBusy else { return }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            setError("Enter the main Mac's IP address or name.")
            return
        }
        let preferences = ClientPreferences()
        preferences.defaults.set(true, forKey: "useManualHost")
        preferences.defaults.set(trimmedHost, forKey: "lastManualHost")
        preferences.rememberQuality(quality, overWiFi: false)
        let endpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(trimmedHost),
            port: AppConstants.defaultPort
        )
        connect(
            endpoints: [endpoint],
            pairingCode: pairingCode,
            requiredInterface: nil,
            interfaceName: nil,
            quality: quality,
            alias: trimmedHost.lowercased()
        )
    }

    func connectUsingSavedPreferences() {
        guard !isBusy else { return }
        let preferences = ClientPreferences()
        if preferences.useManualHost {
            connect(host: preferences.manualHost, pairingCode: "", quality: preferences.quality(overWiFi: false))
        } else if let receiver = discovery.receivers.first(where: {
            preferences.matches(receiverIdentity: $0.pairingIdentity, interfaceName: $0.interface?.name)
        }) {
            connect(to: receiver, pairingCode: "", quality: preferences.quality(overWiFi: receiver.isWiFi))
        } else if let wifi = wifiInsteadOfSavedCable, cableHadItsTime {
            connect(over: wifi, insteadOf: savedRoute(preferences))
        } else if !wakeSavedReceiver(preferences) {
            reportConnectionError(preferences.hasSavedReceiver
                ? "Your main Mac isn't available. Check the cable and that DeskLink is open on it, or choose another connection in DeskLink."
                : "Open DeskLink and pair with your main Mac first.")
        }
    }

    /// The computer name of the saved main Mac, once it has been seen.
    var savedMainMacName: String? {
        let preferences = ClientPreferences()
        if preferences.useManualHost { return preferences.manualHost.isEmpty ? nil : preferences.manualHost }
        guard preferences.hasSavedReceiver else { return nil }
        return discovery.receivers.first { PairingStore.identity(for: $0.pairingIdentity) == preferences.receiverIdentity }?.displayName
            ?? preferences.receiverName
    }

    var canWakeSavedReceiver: Bool {
        let preferences = ClientPreferences()
        return preferences.hasSavedReceiver && !preferences.wakeAddresses(for: preferences.receiverIdentity).isEmpty
    }

    /// The saved main Mac is not announced, most likely because it is asleep. Wake it
    /// and wait for the same identity on the same interface; no other route is used.
    private func wakeSavedReceiver(_ preferences: ClientPreferences) -> Bool {
        let alias = preferences.receiverIdentity
        guard canWakeSavedReceiver, PairingStore.clientSecret(for: alias) != nil else { return false }
        let route = savedRoute(preferences)
        keepSession(onlyWith: route.alias)
        recovery.cancel()
        endingByEscapeChord = false
        remotePower = .awake
        inputPaused = false
        lastRoute = route
        wakeAddresses = preferences.wakeAddresses(for: alias)
        requestWake()
        return keepWakingMainMac()
    }

    /// The saved choice, with the addresses it had if it was used since the app opened.
    private func savedRoute(_ preferences: ClientPreferences) -> Route {
        let alias = preferences.receiverIdentity
        let interfaceName = preferences.interfaceName == "auto" ? nil : preferences.interfaceName
        let known = lastRoute.flatMap { PairingStore.identity(for: $0.alias) == alias && $0.interfaceName == interfaceName ? $0 : nil }
        return Route(endpoints: known?.endpoints ?? [], interface: known?.interface,
                     interfaceName: interfaceName, quality: preferences.quality, alias: alias)
    }

    /// The saved main Mac over Wi-Fi, while its saved cable is missing.
    var wifiInsteadOfSavedCable: DiscoveredReceiver? {
        let preferences = ClientPreferences()
        return wifi(insteadOf: preferences.interfaceName, of: preferences.receiverIdentity)
    }

    /// Choosing Wi-Fi because the cable is missing does not give the cable up.
    func isInsteadOfSavedCable(_ receiver: DiscoveredReceiver) -> Bool {
        guard let wifi = wifiInsteadOfSavedCable else { return false }
        return receiver.interfaceName == wifi.interfaceName
            && PairingStore.identity(for: receiver.pairingIdentity) == PairingStore.identity(for: wifi.pairingIdentity)
    }

    private func wifi(insteadOf interfaceName: String?, of identity: String) -> DiscoveredReceiver? {
        guard ClientPreferences().wifiWithoutCable, let interfaceName, interfaceName != "auto", interfaceName != "awdl0" else { return nil }
        let mainMac = discovery.receivers.filter { PairingStore.identity(for: $0.pairingIdentity) == identity }
        guard !mainMac.contains(where: { $0.interfaceName == interfaceName }) else { return nil }
        return mainMac.first { $0.isSharedWiFi }
    }

    /// The token of the last session means nothing to another main Mac.
    private func keepSession(onlyWith alias: String) {
        if lastRoute.map({ PairingStore.identity(for: $0.alias) }) != PairingStore.identity(for: alias) { resumeToken = nil }
    }

    private var cableWait: TimeInterval {
        let pulled = status == .reconnecting && wakingSince == nil
        return max(discovery.lastChange, wakingSince ?? -.infinity) + (pulled ? pulledCableGrace : cableGrace)
            - ProcessInfo.processInfo.systemUptime
    }
    private var cableHadItsTime: Bool { cableWait <= 0 }

    private func routesChanged() {
        considerCable()
        guard recovery.enabled, remotePower == .awake, !usesWiFiInsteadOfCable, let route = lastRoute,
              wifi(insteadOf: route.interfaceName, of: PairingStore.identity(for: route.alias)) != nil else { return }
        // The cable left while its addresses were being tried: do not hold on to them.
        if status == .connecting { failConnection("The cable was unplugged.") }
        // Or in the middle of a session. The list alone may be wrong, so the main Mac decides.
        else if status == .active { connection?.expectAnswer(within: 1) }
    }

    private func listed(_ route: Route) -> DiscoveredReceiver? {
        let identity = PairingStore.identity(for: route.alias)
        return discovery.receivers.first {
            PairingStore.identity(for: $0.pairingIdentity) == identity && $0.interfaceName == route.interfaceName
        }
    }

    /// The saved cable, plugged in while the session goes over Wi-Fi in its place.
    private var cableToReturnTo: DiscoveredReceiver? {
        guard usesWiFiInsteadOfCable, status == .active, remotePower == .awake, !endingByEscapeChord else { return nil }
        return lastRoute.flatMap(listed)
    }

    /// Changing takes about a second in which nothing typed arrives: wait for a pause of
    /// the hands, but not for ever, and never in the middle of a drag.
    private func considerCable(after delay: TimeInterval = 0) {
        guard cableReturn == nil, cableProbe == nil, cableToReturnTo != nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.cableReturn = nil
            guard let cable = self.cableToReturnTo else { self.cableDueSince = nil; return }
            let now = ProcessInfo.processInfo.systemUptime
            // A plug which keeps failing must not keep interrupting.
            let settling = now - self.lastCableReturn < self.cableSettling * 40 ? self.cableSettling * 10 : self.cableSettling
            let wait = self.discovery.lastChange + settling - now
            if wait > 0 { self.considerCable(after: wait); return }
            let due = self.cableDueSince ?? now
            self.cableDueSince = due
            if !self.inputPaused, self.capture.isButtonDown || (now - self.lastInput < 0.7 && now - due < 20) {
                self.considerCable(after: 0.2)
                return
            }
            self.cableDueSince = nil
            self.probe(cable)
        }
        cableReturn = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(delay, 0.05), execute: work)
    }

    /// Listed is not reachable. Only an answer with the pairing of this same main Mac
    /// ends a session which works.
    private func probe(_ cable: DiscoveredReceiver, candidate: Int = 0) {
        guard let alias = lastRoute?.alias, let secret = PairingStore.clientSecret(for: alias) else { return }
        guard cable.endpoints.indices.contains(candidate) else {
            DeskLinkLogger.shared.warning("The cable is listed, but the main Mac did not answer through it; the session stays on Wi‑Fi.")
            considerCable(after: 10)
            return
        }
        let probe = PeerConnection(endpoint: cable.endpoints[candidate],
                                   parameters: NetworkSupport.tcpParameters(requiredInterface: cable.interface, keys: [("trusted", secret)]),
                                   callbackQueue: .main)
        cableProbe = probe
        let finish: (Bool) -> Void = { [weak self, weak probe] answered in
            guard let self, let probe, self.cableProbe === probe else { return }
            self.cableProbe = nil
            probe.cancel()
            guard self.cableToReturnTo != nil else { return }
            if answered { self.returnToCable(cable, answering: candidate) } else { self.probe(cable, candidate: candidate + 1) }
        }
        probe.onStateChange = { state in
            switch state {
            case .ready: finish(true)
            case .failed, .cancelled, .waiting: finish(false)
            case .setup: break
            }
        }
        probe.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { finish(false) }
    }

    /// The screen stays up and local input stays captured, so that nothing typed meanwhile
    /// lands on the companion. If the cable fails now, this is an ordinary recovery.
    private func returnToCable(_ cable: DiscoveredReceiver, answering candidate: Int) {
        guard let route = lastRoute else { return }
        DeskLinkLogger.shared.info("The cable is back (\(route.interfaceName ?? "?")); the session leaves Wi‑Fi and returns to it, with profile \(route.quality.rawValue).")
        lastCableReturn = ProcessInfo.processInfo.systemUptime
        stopMedia()
        receiverMicrophoneAvailable = false
        stopSamplingResources()
        cancelConnectionTimeout()
        let old = connection; connection = nil; old?.cancel()
        isReturningToCable = true
        connect(endpoints: [cable.endpoints[candidate]] + cable.endpoints.enumerated().filter { $0.offset != candidate }.map(\.element),
                pairingCode: "", requiredInterface: cable.interface, interfaceName: route.interfaceName,
                quality: route.quality, alias: route.alias, resuming: true)
        statusMessage = "Cable connected. Switching from Wi‑Fi…"
        videoDisplay.setNotice("Cable connected. Switching from Wi‑Fi…")
    }

    private func stopConsideringCable() {
        cableReturn?.cancel(); cableReturn = nil
        cableDueSince = nil
        let probe = cableProbe; cableProbe = nil; probe?.cancel()
        isReturningToCable = false
    }

    private func connect(over wifi: DiscoveredReceiver, insteadOf cable: Route, quality: VideoQualityProfile? = nil, resuming: Bool = false) {
        DeskLinkLogger.shared.info("The saved cable (\(cable.interfaceName ?? "?")) is not available; using Wi‑Fi in its place. The saved choice does not change.")
        connect(endpoints: wifi.endpoints, pairingCode: "", requiredInterface: wifi.interface, interfaceName: wifi.interfaceName,
                quality: quality ?? ClientPreferences().wifiQuality, alias: cable.alias, insteadOf: cable, resuming: resuming)
    }

    func shutdown() {
        stopConsideringCable()
        endWake()
        discovery.stop()
        recovery.cancel()
        stopMedia()
        DeskLinkLogger.shared.info("Companion shutting down.")
        stopSamplingResources()
        cancelConnectionTimeout()
        capture.stop()
        power.endSession()
        cancelReconnect()
        videoDisplay.stop()
        endingByEscapeChord = true
        guard let peer = connection else { return }
        connection = nil
        // This connection works on the main queue, which stops with the app. Let the
        // farewell leave first; without it the main Mac holds the place for 30 s.
        var sent = false
        peer.sendAndFinish(kind: .releaseAll) { sent = true }
        let limit = Date().addingTimeInterval(0.5)
        while !sent, Date() < limit { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
        peer.cancel()
    }

    private func connect(
        endpoints: [NWEndpoint],
        pairingCode: String,
        requiredInterface: NWInterface?,
        interfaceName: String?,
        quality: VideoQualityProfile,
        alias: String,
        insteadOf cable: Route? = nil,
        resuming: Bool = false,
        candidate: Int = 0,
        newKey: Data? = nil
    ) {
        guard (!isBusy || resuming || candidate > 0 || newKey != nil), endpoints.indices.contains(candidate) else { return }
        let endpoint = endpoints[candidate]
        let isFirstAttempt = !resuming && candidate == 0 && newKey == nil
        if isFirstAttempt {
            stopConsideringCable()
            recovery.cancel()
            keepSession(onlyWith: alias)
        }

        let normalizedCode = pairingCode.filter(\.isNumber)
        let trustedSecret = newKey ?? (normalizedCode.isEmpty ? PairingStore.clientSecret(for: alias) : nil)
        // With a code, this connection only brings the key; the session follows in another.
        let pairing = trustedSecret == nil && normalizedCode.count == 6
            ? try? Pairing.Companion(code: normalizedCode, id: PairingStore.clientID) : nil
        guard pairing != nil || trustedSecret != nil else {
            if resuming {
                disconnect()
                setError("The saved pairing couldn't be read. Enter the code shown on the main Mac to reconnect.")
            } else {
                setError("Enter the 6-digit pairing code shown on the main Mac.")
            }
            return
        }

        DeskLinkLogger.shared.info(
            "Connecting to \(endpoint.debugDescription) over \(NetworkSupport.interfaceDescription(requiredInterface))."
        )
        endingByEscapeChord = false
        pairingAlias = alias
        lastRoute = cable ?? Route(endpoints: endpoints, interface: requiredInterface,
                                   interfaceName: interfaceName, quality: quality, alias: alias)
        self.quality = quality
        usesWiFiInsteadOfCable = cable != nil
        if isFirstAttempt {
            remotePower = .awake
            inputPaused = false
            // The user asked for this connection: harmless if the main Mac is awake,
            // and saves a full timeout if it is asleep but still listed.
            wakeAddresses = ClientPreferences().wakeAddresses(for: alias)
            requestWake()
        }
        lastConnectionWaitReason = ""
        videoFrameCounter.reset()
        clearVideoFailure()
        status = .connecting
        statusMessage = wakeInProgress ? Self.wakingMessage : "Connecting to the main Mac…"
        connectionPath = ""

        let connection = PeerConnection(
            endpoint: endpoint,
            parameters: NetworkSupport.tcpParameters(requiredInterface: requiredInterface,
                keys: [trustedSecret.map { ("trusted", $0) } ?? ("pairing", Pairing.transportKey)]),
            callbackQueue: .main,
            isTrusted: pairing == nil
        )
        self.connection = connection
        confirmsVideo = false
        camera.stop()
        mainMacHasCamera = false; cameraStatus = nil; cameraOffer = nil
        let route = NetworkSupport.interfaceDescription(requiredInterface)
        var transportReady = false
        let tryAlternative: (String) -> Bool = { [weak self, weak connection] reason in
            guard let self, let connection, self.connection === connection,
                  !transportReady, !self.endingByEscapeChord,
                  endpoints.indices.contains(candidate + 1) else { return false }
            DeskLinkLogger.shared.warning(
                "Address \(endpoint.debugDescription) unavailable (\(reason)); trying another address on the same route: \(route)."
            )
            self.cancelConnectionTimeout()
            self.connection = nil
            connection.cancel()
            self.connect(endpoints: endpoints, pairingCode: normalizedCode, requiredInterface: requiredInterface,
                         interfaceName: interfaceName, quality: quality, alias: alias, insteadOf: cable,
                         resuming: resuming, candidate: candidate + 1, newKey: newKey)
            return true
        }

        connection.onStateChange = { [weak self, weak connection] state in
            guard let self, let connection, self.connection === connection else { return }
            // Awake but unavailable: report it now instead of trying to wake it.
            if connection.refused, self.remotePower == .awake { self.endWake() }
            switch state {
            case .ready(let path):
                transportReady = true
                self.scheduleConnectionTimeout(for: connection, route: route, endpoint: endpoint.debugDescription)
                DeskLinkLogger.shared.info("Connection ready over: \(path).")
                if let pairing {
                    guard let payload = try? JSONEncoder.deskLink.encode(pairing.start) else {
                        self.failConnection("Pairing couldn't start.", recoverable: false)
                        return
                    }
                    self.connectionPath = path
                    self.status = .waitingForApproval
                    self.statusMessage = "Checking the pairing code…"
                    connection.send(kind: .pairingStart, payload: payload)
                    return
                }
                let displayRequest = DisplayRequest.currentCompanionDisplay(quality: quality, sharp: ClientPreferences().sharpImage)
                DeskLinkLogger.shared.info("Display requested: \(displayRequest.summary); profile \(quality.rawValue)\(displayRequest.isSharp ? ", full resolution" : ""); video \(displayRequest.videoWidth) × \(displayRequest.videoHeight) at \(Int(displayRequest.videoRefreshRate.rounded())) fps.")
                let hello = HelloMessage(
                    protocolVersion: AppConstants.protocolVersion,
                    deviceName: Host.current().localizedName ?? "Mac",
                    displayRequest: displayRequest,
                    trustedSecret: trustedSecret,
                    clientID: PairingStore.clientID,
                    resumeToken: self.resumeToken,
                    wake: self.wakeRequested ? true : nil,
                    videoReceipts: true,
                    camera: true,
                    insteadOfCable: cable == nil ? nil : true,
                    appVersion: AppVersion.current?.description
                )
                guard let payload = try? JSONEncoder.deskLink.encode(hello) else {
                    self.failConnection("Pairing couldn't start.")
                    return
                }
                DispatchQueue.main.async {
                    guard self.connection === connection else { return }
                    self.connectionPath = path
                    self.status = .waitingForApproval
                    self.statusMessage = self.wakeInProgress ? Self.wakingMessage : "Connecting to your paired Mac…"
                }
                connection.send(kind: .hello, payload: payload)

            case .waiting(let message):
                if self.isActive, self.remotePower == .awake {
                    self.failConnection(message)
                    return
                }
                self.lastConnectionWaitReason = message
                DeskLinkLogger.shared.warning(
                    "Connection waiting for a route over \(NetworkSupport.interfaceDescription(requiredInterface)): \(message)"
                )
                DispatchQueue.main.async {
                    guard self.connection === connection, !self.wakeInProgress,
                          self.status == .connecting || self.status == .waitingForApproval else {
                        return
                    }
                    self.statusMessage =
                        "Waiting for \(NetworkSupport.interfaceDescription(requiredInterface))… \(message)"
                }

            case .failed(let message):
                if self.endingByEscapeChord { break }
                if tryAlternative(message) { return }
                DeskLinkLogger.shared.error("Connection failed: \(message)")
                self.failConnection(message)

            case .cancelled:
                if tryAlternative("transport closed") { return }
                self.cancelConnectionTimeout()
                DeskLinkLogger.shared.info("Connection cancelled.")
                DispatchQueue.main.async {
                    guard self.connection === connection else { return }
                    if self.remotePower != .awake && !self.endingByEscapeChord {
                        self.stopMedia()
                        self.connection = nil
                        self.waitForMainMacWake()
                        return
                    }
                    if self.recovery.enabled && !self.endingByEscapeChord {
                        self.beginRecovery("The connection was interrupted.")
                        return
                    }
                    if !self.endingByEscapeChord, self.keepWakingMainMac() { return }
                    self.endWake()
                    self.stopMedia()
                    self.capture.stop()
                    self.power.endSession()
                    self.videoDisplay.stop()
                    self.stopSamplingResources()
                    self.connection = nil
                    if self.endingByEscapeChord {
                        self.status = .idle
                        self.statusMessage = "Session ended with the shortcut."
                    } else if self.status != .error {
                        self.status = .error
                        self.statusMessage = "The connection was closed."
                    }
                }

            case .setup:
                break
            }
        }

        connection.onFrame = { [weak self, weak connection] frame in
            guard let self, let connection, self.connection === connection else { return }
            if let pairing {
                guard let key = self.continuePairing(pairing, frame: frame, alias: alias, connection: connection) else { return }
                self.cancelConnectionTimeout()
                self.connection = nil
                connection.cancel()
                self.connect(endpoints: endpoints, pairingCode: "", requiredInterface: requiredInterface,
                             interfaceName: interfaceName, quality: quality, alias: alias, insteadOf: cable,
                             candidate: candidate, newKey: key)
                return
            }
            switch frame.kind {
            case .helloAcknowledgement:
                self.handleAcknowledgement(frame.payload, connection: connection)
            case .error:
                let message = String(data: frame.payload, encoding: .utf8) ?? "The main Mac reported an error."
                self.failConnection(message, recoverable: false)
            case .goodbye:
                self.recovery.cancel()
                self.endingByEscapeChord = true
                self.stopMedia()
                connection.cancel()
            case .microphoneStatus:
                if let status = try? JSONDecoder.deskLink.decode(MicrophoneStatus.self, from: frame.payload) {
                    self.receiverMicrophoneAvailable = status.available
                    self.microphoneMessage = status.message
                    self.updateMicrophone()
                }
            case .cameraStatus:
                // A request counts only while the camera is offered: one made during a pause
                // must not turn it on when the session resumes.
                guard self.cameraOffer?.available == true,
                      let status = try? JSONDecoder.deskLink.decode(CameraStatus.self, from: frame.payload) else { return }
                if status.keyFrame == true { self.camera.requestKeyFrame() }
                self.cameraStatus = status
                self.updateCamera()
            case .cameraReceived:
                self.camera.delivered()
            case .update:
                if let message = try? JSONDecoder.deskLink.decode(UpdateMessage.self, from: frame.payload) {
                    DispatchQueue.main.async {
                        guard self.connection === connection, self.status == .active else { return }
                        self.onUpdateMessage?(message)
                    }
                }
            case .videoConfiguration:
                self.handleVideoConfiguration(frame.payload)
            case .videoFrame:
                // Whatever becomes of it, there is room for another: the network delivered this
                // one and the decoder is done with it. A slow companion slows the main Mac down
                // instead of falling behind.
                let received = { if self.confirmsVideo { connection.send(kind: .videoReceived) } }
                if let frame = VideoFrameMessage(data: frame.payload) {
                    self.videoFrameCounter.increment()
                    self.videoDisplay.display(frame, whenDone: received)
                } else {
                    received()
                }
            case .videoStatus:
                let message = String(data: frame.payload, encoding: .utf8) ?? "Video active."
                DispatchQueue.main.async {
                    self.videoDisplay.setSenderStatus(message)
                    self.clearVideoFailure()
                }
            case .videoError:
                let message = String(data: frame.payload, encoding: .utf8) ?? "The video failed."
                DispatchQueue.main.async {
                    self.reportVideoFailure(message)
                }
            case .powerState:
                if let text = String(data: frame.payload, encoding: .utf8), let state = RemotePowerState(rawValue: text) {
                    DispatchQueue.main.async { self.applyRemotePower(state) }
                }
            default:
                break
            }
        }

        connection.start()
        scheduleConnectionTimeout(
            for: connection,
            route: route,
            endpoint: endpoint.debugDescription,
            duration: endpoints.indices.contains(candidate + 1) || isReturningToCable ? 3 : (wakeInProgress ? 5 : 10),
            onTimeout: { tryAlternative("timed out before pairing") }
        )
    }

    /// The key for the session, at the end. Until then nothing from the other side is trusted:
    /// any message out of its place ends the pairing.
    private func continuePairing(_ pairing: Pairing.Companion, frame: WireFrame, alias: String,
                                 connection: PeerConnection) -> Data? {
        do {
            switch frame.kind {
            case .pairingReply:
                let reply = try JSONDecoder.deskLink.decode(Pairing.Reply.self, from: frame.payload)
                connection.send(kind: .pairingConfirmation, payload: try JSONEncoder.deskLink.encode(pairing.confirm(reply)))
                return nil
            case .pairingResult:
                let result = try JSONDecoder.deskLink.decode(Pairing.Result.self, from: frame.payload)
                let (key, mainMacID) = try pairing.finish(result)
                DeskLinkLogger.shared.info("Paired with the main Mac.")
                // The code is spent: keep the key even if the session can't start now.
                _ = PairingStore.remember(secret: key, receiverID: mainMacID, alias: alias)
                completedPairings += 1
                return key
            case .pairingRefused:
                let refusal = String(data: frame.payload, encoding: .utf8).flatMap(Pairing.Refusal.init)
                DeskLinkLogger.shared.warning("Pairing refused: \(refusal?.rawValue ?? "unknown reason").")
                failConnection(Self.message(for: refusal), recoverable: false)
                return nil
            default:
                throw CPace.InvalidShare()
            }
        } catch {
            DeskLinkLogger.shared.error("Pairing stopped: the other Mac didn't prove that it knows the code.")
            failConnection("Pairing stopped because the other Mac couldn't prove that it knows the code. Check that you chose the right Mac and try again.", recoverable: false)
            return nil
        }
    }

    private static func message(for refusal: Pairing.Refusal?) -> String {
        switch refusal {
        case .wrongCode: return "That code isn't right. Enter the one shown on the main Mac now."
        case .paused: return "Pairing is paused after several wrong codes. On the main Mac, choose New Code and enter the one it shows."
        case .busy: return "Another Mac is already connected."
        case .incompatible: return "The two Macs have incompatible versions of DeskLink. Update both."
        case nil: return "The main Mac refused to pair."
        }
    }

    private func handleAcknowledgement(_ data: Data, connection: PeerConnection) {
        guard let acknowledgement = try? JSONDecoder.deskLink.decode(
            HelloAcknowledgement.self,
            from: data
        ) else {
            failConnection("The main Mac sent an invalid pairing response.", recoverable: false)
            return
        }

        guard acknowledgement.accepted else {
            DeskLinkLogger.shared.warning("Pairing refused: \(acknowledgement.message)")
            failConnection(acknowledgement.message, recoverable: acknowledgement.retryable == true,
                           refusal: acknowledgement.waking == true ? .waking : .denied)
            return
        }

        DeskLinkLogger.shared.info("Pairing accepted by the main Mac.")
        confirmsVideo = acknowledgement.videoReceipts == true
        mainMacHasCamera = acknowledgement.camera == true
        cancelConnectionTimeout()
        DispatchQueue.main.async {
            guard self.connection === connection else { return }
            self.otherVersion = acknowledgement.appVersion.flatMap(AppVersion.init)
            if let id = acknowledgement.receiverID, let secret = acknowledgement.trustedSecret {
                let saved = PairingStore.remember(secret: secret, receiverID: id, alias: self.pairingAlias)
                if saved, let receiver = self.discovery.receivers.first(where: { $0.pairingIdentity == self.pairingAlias }) {
                    PairingStore.rememberName(receiver.name, of: id)
                    ClientPreferences().defaults.set(receiver.displayName, forKey: ClientPreferences.receiverNameKey)
                }
                self.pairingMessage = saved ? "" : "Connected, but the pairing couldn't be saved in Keychain. You'll need the code again next time."
            }
            self.isWakingMainMac = false
            if let addresses = acknowledgement.wakeAddresses, !addresses.isEmpty {
                self.wakeAddresses = addresses
                let preferences = ClientPreferences()
                for name in Set([self.pairingAlias, acknowledgement.receiverID ?? self.pairingAlias]) {
                    preferences.rememberWakeAddresses(addresses, for: name)
                }
            }
            self.resumeToken = acknowledgement.resumeToken
            self.recovery.arm()
            connection.enableHeartbeat()
            do {
                if !self.inputPaused { LocalForeground.activate() }
                self.videoDisplay.setSleeping(self.remotePower != .awake)
                self.videoDisplay.setLocalAccess(self.inputPaused)
                self.videoDisplay.present()
                if !self.inputPaused { try self.capture.start(
                    onEvent: { [weak self] kind, data in self?.forward(kind: kind, data: data) },
                    onEscapeChord: { [weak self] in
                        self?.finishUsingEscapeChord()
                    },
                    onPauseChord: { [weak self] in
                        DispatchQueue.main.async { self?.pauseInput() }
                    }
                ) }
                self.videoDisplay.setLocalAccess(self.inputPaused)
                if !self.inputPaused { self.power.keepClientAwake(display: self.remotePower == .awake) }
                self.cancelReconnect()
                self.status = .active
                self.statusMessage = self.inputPaused ? "The keyboard and trackpad are controlling this Mac." : self.dedicatedMessage
                if self.usesWiFiInsteadOfCable {
                    self.announce("Cable not found. Using Wi‑Fi.", in: connection)
                    self.considerCable()
                } else if self.isReturningToCable {
                    self.videoDisplay.setNotice(nil)
                    self.announce("Back on the cable.", in: connection)
                }
                self.isReturningToCable = false
                self.startSamplingResources()
                self.updateMicrophone()
                DeskLinkLogger.shared.info("Input capture started.")
            } catch {
                DeskLinkLogger.shared.error("Input capture could not start: \(error.localizedDescription)")
                self.capture.stop()
                self.recovery.cancel()
                self.stopMedia()
                self.power.endSession()
                self.videoDisplay.stop()
                connection.sendAndFinish(kind: .releaseAll, completion: { connection.cancel() })
                self.connection = nil
                self.setError(error.localizedDescription)
            }
        }
    }

    private func finishUsingEscapeChord() {
        DispatchQueue.main.async { self.disconnect() }
    }

    func disconnect() {
        stopConsideringCable()
        recovery.cancel()
        stopMedia()
        endingByEscapeChord = true
        endWake()
        cancelReconnect()
        capture.stop()
        power.endSession()
        videoDisplay.stop()
        stopSamplingResources()
        cancelConnectionTimeout()
        if let peer = connection {
            peer.sendAndFinish(kind: .releaseAll, completion: { peer.cancel() })
        }
        connection = nil
        remotePower = .awake
        inputPaused = false
        status = .idle
        statusMessage = "Session ended."
    }

    func send(_ message: UpdateMessage) {
        guard status == .active, otherVersion != nil, let data = try? JSONEncoder.deskLink.encode(message) else { return }
        connection?.send(kind: .update, payload: data)
    }

    func pauseInput() {
        guard isActive || isReturningToCable, !inputPaused else { return }
        capture.stop()
        stopMedia()
        if isActive { connection?.send(kind: .suspendInput) }
        inputPaused = true
        power.endSession()
        videoDisplay.setLocalAccess(true)
        LocalForeground.activate()
        statusMessage = "The keyboard and trackpad are controlling this Mac."
    }

    func resumeInput() {
        guard isActive, inputPaused else { return }
        do {
            try capture.start(onEvent: { [weak self] kind, data in self?.forward(kind: kind, data: data) },
                onEscapeChord: { [weak self] in self?.finishUsingEscapeChord() },
                onPauseChord: { [weak self] in DispatchQueue.main.async { self?.pauseInput() } })
            inputPaused = false
            // An explicit Resume is allowed to activate the app. Passive wake/
            // lock notifications must never steal focus from system security UI.
            LocalForeground.activate()
            videoDisplay.setLocalAccess(false)
            if remotePower == .awake { power.keepClientAwake(display: true) }
            else { power.sleepClientDisplay() }
            statusMessage = dedicatedMessage
            updateMicrophone()
        } catch { videoErrorMessage = error.localizedDescription }
    }

    /// The companion pointer showed up next to the main Mac's. Captured input already
    /// belongs to the main Mac, so coming to the front takes nothing from the user.
    private func recoverLocalPointer(_ symptom: String) {
        guard isActive, !inputPaused, capture.isRunning, !LocalSession.isScreenLocked,
              pointerRecovery.allows(now: ProcessInfo.processInfo.systemUptime) else { return }
        DeskLinkLogger.shared.warning("Local pointer \(symptom) during the session (app active=\(NSApp.isActive), frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none")); hiding and locking it again.")
        if !NSApp.isActive { LocalForeground.activate() }
        videoDisplay.reassertPresentation()
    }

    func wakeMainMac() {
        guard isBusy else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastWakeAttempt > 2 else { return }
        lastWakeAttempt = now
        DeskLinkLogger.shared.info("Asking the main Mac to wake; remote state \(remotePower.rawValue).")
        requestWake()
        if !inputPaused { power.userActivity(force: true) }
        if status == .sleeping {
            statusMessage = Self.wakingMessage
            scheduleReconnect()
        }
    }

    private var acceptsWakeGesture: Bool {
        ProcessInfo.processInfo.systemUptime - remoteSleepStarted > sleepGrace
    }

    private var wakeInProgress: Bool { wakeRequested && (isWakingMainMac || remotePower != .awake) }

    /// Starts or extends a wake request. Reached only from a user gesture.
    private func requestWake() {
        wakeDeadline = ProcessInfo.processInfo.systemUptime + wakeWindow
        wakeUnanswered = false
        if wakeTimer == nil {
            wakingSince = remotePower != .awake && !usesWiFiInsteadOfCable ? ProcessInfo.processInfo.systemUptime : nil
            let timer = Timer(timeInterval: wakeInterval, repeats: true) { [weak self] _ in self?.repeatWake() }
            wakeTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
        if remotePower != .awake { videoDisplay.setNotice("Waking the main Mac…") }
        sendWake()
    }

    private func sendWake() {
        if !wakeAddresses.isEmpty { WakeOnLAN.wake(addresses: wakeAddresses) }
        // Before authentication the request travels inside Hello instead.
        if status == .active { connection?.send(kind: .wake) }
    }

    private func repeatWake() {
        guard ProcessInfo.processInfo.systemUptime >= wakeDeadline else { sendWake(); return }
        stopWakeRequest()
        if remotePower != .awake {
            DeskLinkLogger.shared.warning("The main Mac did not wake within \(Int(wakeWindow)) s; waiting for another key or click.")
            wakeUnanswered = true
            videoDisplay.setNotice(Self.unansweredMessage)
            if status == .sleeping { cancelReconnect() }
            if isActive { statusMessage = Self.unansweredMessage }
        } else if isWakingMainMac, connection == nil {
            setError(wakeFailureMessage)
        } // Otherwise the attempt in progress still decides the outcome.
    }

    private func stopWakeRequest() {
        wakeTimer?.invalidate()
        wakeTimer = nil
        wakingSince = nil
    }

    private func endWake() {
        stopWakeRequest()
        wakeUnanswered = false
        if isWakingMainMac { isWakingMainMac = false }
        videoDisplay.setNotice(nil)
    }

    /// Without a session: leave local input alone and try again while the request
    /// lasts. False when there is no reason to believe that the main Mac is asleep.
    private func keepWakingMainMac(answered: Bool = false) -> Bool {
        guard wakeRequested, !recovery.enabled, remotePower == .awake,
              answered || isWakingMainMac || !wakeAddresses.isEmpty,
              let alias = lastRoute?.alias, PairingStore.clientSecret(for: alias) != nil else { return false }
        cancelConnectionTimeout()
        let old = connection; connection = nil; old?.cancel()
        if !isWakingMainMac {
            DeskLinkLogger.shared.info("The main Mac is asleep or absent; repeating the wake request for up to \(Int(wakeWindow)) s.")
            isWakingMainMac = true
        }
        status = .connecting
        statusMessage = Self.wakingMessage
        scheduleReconnect()
        return true
    }

    private func forward(kind: WireKind, data: Data) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isBusy, !self.inputPaused, !self.endingByEscapeChord else { return }
            if self.remotePower != .awake {
                if self.acceptsWakeGesture, RemoteWakeIntent.shouldWake(kind: kind, payload: data) { self.wakeMainMac() }
                return // The gesture which wakes the main Mac must not click an unknown window.
            }
            self.lastInput = ProcessInfo.processInfo.systemUptime
            guard self.status == .active else { return } // Returning to the cable: there is no session yet.
            self.connection?.send(kind: kind, payload: data)
        }
    }

    private func applyRemotePower(_ state: RemotePowerState) {
        guard isActive else { return }
        DeskLinkLogger.shared.info("Power state from the main Mac: \(state.rawValue); input paused=\(inputPaused).")
        // Screens off, then system sleep: the main Mac was told to sleep after any
        // earlier gesture. Waking goes the other way, so this is not its progress.
        if state == .systemAsleep, remotePower == .displaysAsleep { endWake() }
        if state == .systemAsleep, !wakeRequested { remoteSleepStarted = ProcessInfo.processInfo.systemUptime }
        remotePower = state
        if state != .awake { clearVideoFailure() }
        updateMicrophone()
        videoDisplay.setSleeping(state != .awake)
        if state == .awake {
            endWake()
            if !inputPaused {
                power.keepClientAwake(display: true)
                power.userActivity(force: true)
                videoDisplay.reassertPresentation()
            }
            statusMessage = inputPaused ? "The keyboard and trackpad are controlling this Mac." : dedicatedMessage
            considerCable()
        } else if wakeRequested {
            // The main Mac reports where it is waking from; keep this display lit.
            videoDisplay.setNotice("Waking the main Mac…")
            statusMessage = Self.wakingMessage
        } else {
            if !inputPaused { power.sleepClientDisplay() }
            statusMessage = "The main Mac is asleep. Press a key or click to wake it."
        }
    }

    private func waitForMainMacWake() {
        status = .sleeping
        statusMessage = wakeRequested ? Self.wakingMessage : wakeUnanswered ? Self.unansweredMessage
            : "The main Mac is asleep. Press a key or click to wake it. ⌘⌥⇧X ends the session."
        if wakeRequested { scheduleReconnect() }
    }

    /// Continuous movement repeats the gesture, so never postpone a pending attempt.
    private func scheduleReconnect() {
        guard reconnectWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reconnectWork = nil
            guard self.connection == nil, self.status == .sleeping || self.isWakingMainMac else { return }
            if !self.resumeSavedRoute(), self.wakeRequested { self.scheduleReconnect() }
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wakeInterval, execute: work)
    }

    private func cancelReconnect() {
        reconnectWork?.cancel()
        reconnectWork = nil
    }

    private enum Refusal { case waking, denied }

    private func failConnection(_ message: String, recoverable: Bool = true, refusal: Refusal? = nil) {
        let failingConnection = connection
        DispatchQueue.main.async {
            guard self.connection === failingConnection else { return }
            self.stopMedia()
            if refusal == .waking, self.wakingSince == nil { self.wakingSince = ProcessInfo.processInfo.systemUptime }
            // A revoked credential or incompatible version is final even if asleep.
            if recoverable && self.remotePower != .awake && !self.endingByEscapeChord {
                self.cancelConnectionTimeout()
                self.connection?.cancel()
                self.connection = nil
                self.waitForMainMacWake()
                return
            }
            if recoverable && self.recovery.enabled && !self.endingByEscapeChord {
                self.beginRecovery(message)
                return
            }
            if recoverable, refusal != .denied, !self.endingByEscapeChord,
               self.keepWakingMainMac(answered: refusal == .waking) { return }
            let failure = recoverable && refusal == nil && self.isWakingMainMac ? self.wakeFailureMessage : message
            self.recovery.cancel()
            self.capture.stop()
            self.power.endSession()
            self.videoDisplay.stop()
            self.stopSamplingResources()
            self.cancelConnectionTimeout()
            self.connection?.cancel()
            self.connection = nil
            self.setError(failure)
        }
    }

    private func beginRecovery(_ reason: String) {
        guard recovery.enabled, !endingByEscapeChord else { return }
        stopConsideringCable()
        endWake()
        // Restore local control before trying again. No old input or microphone
        // buffers are replayed after recovery. Wi-Fi is used only as resumeSavedRoute allows.
        stopMedia()
        receiverMicrophoneAvailable = false
        capture.stop()
        power.endSession()
        videoDisplay.stop()
        stopSamplingResources()
        cancelConnectionTimeout()
        let old = connection; connection = nil; old?.cancel()
        status = .reconnecting
        if microphoneEnabled { microphoneMessage = "Microphone stopped while the connection is restored." }
        guard let delay = recovery.nextDelay() else { return }
        statusMessage = "Connection lost. This Mac has its keyboard and trackpad back. Trying again in \(Int(delay)) s. ⌘⌥⇧X cancels."
        DeskLinkLogger.shared.warning("Reconnecting: \(reason); attempt \(recovery.attempt), waiting \(delay) s.")
        recover(after: delay)
    }

    private func recover(after delay: TimeInterval) {
        cancelReconnect()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reconnectWork = nil
            guard self.recovery.enabled, !self.endingByEscapeChord,
                  self.status == .reconnecting else { return }
            self.resumeSavedRoute()
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    @discardableResult
    private func resumeSavedRoute() -> Bool {
        guard let route = lastRoute else { return false }
        let receiver = listed(route)
        if receiver == nil, let wifi = wifi(insteadOf: route.interfaceName, of: PairingStore.identity(for: route.alias)) {
            if cableHadItsTime {
                connect(over: wifi, insteadOf: route, resuming: true)
                return true
            }
            if status == .reconnecting {
                statusMessage = "The cable isn't responding. Switching to Wi‑Fi in a moment. ⌘⌥⇧X cancels."
                recover(after: max(cableWait, 0.05))
                return true
            }
            // Only a cable session which slept goes on with the addresses it had: the
            // cable of a waking main Mac answers before it is listed again.
            if status != .sleeping || usesWiFiInsteadOfCable { return false }
        }
        let endpoints = receiver?.endpoints ?? route.endpoints
        guard !endpoints.isEmpty else { return false }
        connect(endpoints: endpoints, pairingCode: "",
                requiredInterface: receiver?.interface ?? route.interface, interfaceName: route.interfaceName,
                quality: route.quality, alias: route.alias, resuming: true)
        return true
    }

    func setMicrophoneEnabled(_ enabled: Bool) {
        microphoneEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "desklinkMicrophoneEnabled")
        guard enabled else { stopMicrophone(); microphoneMessage = "Microphone off."; return }
        requestMicrophonePermission()
    }

    func refreshMicrophonePermission() {
        let permission = AVCaptureDevice.authorizationStatus(for: .audio)
        if microphonePermission != permission { microphonePermission = permission }
    }

    /// Explicitly callable before enabling capture or even connecting. Requesting
    /// consent alone never starts an audio engine, changes TCC or resets a denial.
    func requestMicrophonePermission() {
        refreshMicrophonePermission()
        let authorization = AVCaptureDevice.authorizationStatus(for: .audio)
        DeskLinkLogger.shared.info("Microphone permission requested by the user; state=\(authorization.rawValue), session=\(status), enabled=\(microphoneEnabled).")
        if authorization == .notDetermined {
            if isActive { pauseInput() } // Never cover the privacy consent dialog.
            LocalForeground.activate()
            microphoneMessage = "macOS is asking for your permission. Nothing is being recorded."
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] allowed in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.refreshMicrophonePermission()
                    DeskLinkLogger.shared.info("Microphone permission answered: allowed=\(allowed), state=\(AVCaptureDevice.authorizationStatus(for: .audio).rawValue).")
                    self.microphoneMessage = allowed ? "Ready. The microphone turns on during a session." : "Allow DeskLink in System Settings → Privacy & Security → Microphone."
                    self.updateMicrophone()
                }
            }
        } else {
            if authorization == .authorized, !isActive {
                microphoneMessage = "Ready. The microphone turns on during a session."
            } else if authorization == .denied || authorization == .restricted {
                microphoneMessage = "Allow DeskLink in System Settings → Privacy & Security → Microphone."
            }
            updateMicrophone()
        }
    }

    func openMicrophoneSettings() {
        if isActive { pauseInput() }
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") else { return }
        NSWorkspace.shared.open(url)
    }

    func setMicrophoneMuted(_ muted: Bool) {
        microphoneMuted = muted
        updateMicrophone()
    }

    private func updateMicrophone() {
        guard status == .active, remotePower == .awake, !inputPaused,
              microphoneEnabled, !microphoneMuted, receiverMicrophoneAvailable,
              AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            stopMicrophone()
            if microphoneMuted { microphoneMessage = "Muted." }
            else if inputPaused { microphoneMessage = "Off while the session is paused." }
            else if remotePower != .awake { microphoneMessage = "Off while the main Mac sleeps." }
            else if microphoneEnabled, AVCaptureDevice.authorizationStatus(for: .audio) == .denied {
                microphoneMessage = "Allow DeskLink in System Settings → Privacy & Security → Microphone, then reopen DeskLink."
            }
            return
        }
        microphoneSessionRequested = true
        microphone.start { [weak self] payload, completion in
            guard let self, self.isActive, self.remotePower == .awake, !self.inputPaused,
                  self.microphoneEnabled, !self.microphoneMuted, let connection = self.connection else { completion(); return }
            connection.send(kind: .microphone, payload: payload, completion: completion)
        }
    }

    private func stopMicrophone() {
        microphone.stop()
        if microphoneSessionRequested {
            microphoneSessionRequested = false
            connection?.send(kind: .microphone, payload: MicrophonePacket(sequence: 0, samples: []).encoded)
        }
    }

    // MARK: Camera

    func setCameraEnabled(_ enabled: Bool) {
        cameraEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "desklinkCameraEnabled")
        DeskLinkLogger.shared.info("Camera sharing turned \(enabled ? "on" : "off") by the user.")
        if enabled { requestCameraPermission() } else { updateCamera() }
    }

    func refreshCameraPermission() {
        let permission = CameraPermission.status
        if cameraPermission != permission { cameraPermission = permission }
    }

    /// Asking for consent never turns the camera on.
    func requestCameraPermission() {
        refreshCameraPermission()
        if CameraPermission.status == .notDetermined {
            if isActive { pauseInput() } // Never cover the privacy consent dialog.
            LocalForeground.activate()
            CameraPermission.request { [weak self] allowed in
                DispatchQueue.main.async {
                    DeskLinkLogger.shared.info("Camera permission answered: allowed=\(allowed).")
                    self?.refreshCameraPermission()
                    self?.updateCamera()
                }
            }
        }
        updateCamera()
    }

    func openCameraSettings() {
        if isActive { pauseInput() }
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") else { return }
        NSWorkspace.shared.open(url)
    }

    /// The only place which turns the camera on: the user allows it, the session is in use
    /// and an app on the main Mac has it open. Runs after every change in any of these.
    private func updateCamera() {
        let authorization = CameraPermission.status
        let available = cameraEnabled && authorization == .authorized && status == .active
            && remotePower == .awake && !inputPaused && mainMacHasCamera && connection != nil
        offerCamera(available)
        let inUse = available && cameraStatus?.wanted == true
        if inUse, let connection {
            camera.start(format: CameraFormat(quality: quality)) { [weak connection] payload, completion in
                guard let connection else { completion(); return }
                connection.send(kind: .cameraFrame, payload: payload, completion: completion)
            }
        } else {
            camera.stop()
            cameraProblem = ""
        }
        if cameraInUse != inUse { cameraInUse = inUse }

        let message: String
        if !cameraEnabled { message = "Camera off." }
        else if authorization == .notDetermined { message = "macOS is asking for your permission. The camera stays off." }
        else if authorization != .authorized { message = "Allow DeskLink in System Settings → Privacy & Security → Camera." }
        else if status != .active { message = "Ready. The camera turns on only while an app on the main Mac uses it." }
        else if !mainMacHasCamera { message = "Update DeskLink on the main Mac to use the camera." }
        else if inputPaused { message = "Off while the session is paused." }
        else if remotePower != .awake { message = "Off while the main Mac sleeps." }
        else if inUse { message = cameraProblem.isEmpty ? "On. An app on the main Mac is using it." : cameraProblem }
        else { message = cameraStatus?.message ?? "Checking the main Mac's virtual camera…" }
        if cameraMessage != message { cameraMessage = message }
    }

    private func offerCamera(_ available: Bool) {
        let offer = CameraOffer(available: available)
        guard mainMacHasCamera, let connection, cameraOffer != offer, available || cameraOffer != nil,
              let payload = try? JSONEncoder.deskLink.encode(offer) else { return }
        cameraOffer = offer
        if !available { cameraStatus = nil }
        connection.send(kind: .cameraOffer, payload: payload)
    }

    private func stopCamera() {
        camera.stop()
        offerCamera(false)
        if cameraInUse { cameraInUse = false }
        cameraProblem = ""
    }

    /// Everything which leaves this Mac besides keyboard and trackpad.
    private func stopMedia() {
        stopMicrophone()
        stopCamera()
    }

    private func setError(_ message: String) {
        DeskLinkLogger.shared.error("Companion error: \(message)")
        endWake()
        cancelReconnect()
        status = .error
        statusMessage = message
    }

    private func scheduleConnectionTimeout(
        for connection: PeerConnection,
        route: String,
        endpoint: String,
        duration: TimeInterval = 10,
        onTimeout: (() -> Bool)? = nil
    ) {
        cancelConnectionTimeout()
        let timeout = DispatchWorkItem { [weak self, weak connection] in
            guard let self,
                  let connection,
                  self.connection === connection,
                  self.status == .connecting || self.status == .waitingForApproval else {
                return
            }
            if onTimeout?() == true { return }
            DeskLinkLogger.shared.error(
                "Timed out connecting to \(endpoint) over \(route). Latest reason: \(self.lastConnectionWaitReason.isEmpty ? "none given by macOS" : self.lastConnectionWaitReason)."
            )
            let reason = self.lastConnectionWaitReason.isEmpty
                ? ""
                : " macOS said: \(self.lastConnectionWaitReason)."
            self.failConnection(
                "The connection over \(NetworkSupport.plainName(route)) didn't work.\(reason) Check that DeskLink is open and up to date on both Macs. If the main Mac no longer recognizes this one, enter its current pairing code."
            )
        }
        connectionTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: timeout)
    }

    private func cancelConnectionTimeout() {
        connectionTimeout?.cancel()
        connectionTimeout = nil
    }

    private func reportVideoFailure(_ message: String) {
        videoErrorMessage = message
        if videoNoticeShown { showVideoNotice(); return }
        // Capture is often refused for a moment after waking and then recovers.
        guard videoNoticeWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.videoNoticeWork = nil
            self?.showVideoNotice()
        }
        videoNoticeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + videoNoticeDelay, execute: work)
    }

    private func showVideoNotice() {
        guard status == .active, remotePower == .awake, !videoErrorMessage.isEmpty else { return }
        if !videoNoticeShown { DeskLinkLogger.shared.warning("No image from the main Mac: \(videoErrorMessage)") }
        videoNoticeShown = true
        videoDisplay.setNotice("No image from the main Mac\n\n\(videoErrorMessage)\n\nThe keyboard and trackpad still work. ⌘⌥⇧X ends the session.")
    }

    private var dedicatedMessage: String {
        usesWiFiInsteadOfCable
            ? "The keyboard and trackpad are controlling the main Mac over Wi‑Fi, until the cable is back."
            : "The keyboard and trackpad are controlling the main Mac."
    }

    /// A change of route is never silent: the image and the network are not the same.
    private func announce(_ notice: String, in connection: PeerConnection) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self, weak connection] in
            guard let self, let connection, self.connection === connection, self.status == .active,
                  self.remotePower == .awake, !self.videoNoticeShown else { return }
            self.videoDisplay.setNotice(notice)
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak connection] in
                // Something more important may have taken its place.
                guard let self, let connection, self.connection === connection,
                      !self.videoNoticeShown, !self.wakeRequested, !self.wakeUnanswered else { return }
                self.videoDisplay.setNotice(nil)
            }
        }
    }

    private func clearVideoFailure() {
        videoErrorMessage = ""
        videoNoticeWork?.cancel()
        videoNoticeWork = nil
        guard videoNoticeShown else { return }
        videoNoticeShown = false
        videoDisplay.setNotice(nil)
    }

    private func handleVideoConfiguration(_ data: Data) {
        guard let configuration = try? JSONDecoder.deskLink.decode(
            VideoStreamConfiguration.self,
            from: data
        ) else {
            DispatchQueue.main.async {
                self.videoErrorMessage = "The main Mac sent an invalid video configuration."
            }
            return
        }
        videoDisplay.configure(configuration)
        DispatchQueue.main.async {
            // Repeated SPS/PPS must not erase the measured sender status.
            self.clearVideoFailure()
        }
    }

    private func startSamplingResources() {
        stopSamplingResources()
        resources.start(role: "companion")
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
