import AppKit
import CoreGraphics
import Foundation
import Network

final class PeerConnection {
    enum State {
        case setup
        case ready(path: String)
        case waiting(String)
        case failed(String)
        case cancelled
    }

    let id = UUID()
    let endpoint: NWEndpoint
    private(set) var remoteClosed = false
    /// The other Mac answered but will not talk to us: no receiver on the port, or
    /// a TLS alert because the credential is wrong or revoked. It is not asleep.
    private(set) var refused = false

    var onFrame: ((WireFrame) -> Void)?
    var onStateChange: ((State) -> Void)?

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let requiredInterface: NWInterface?
    private let decoder = FrameDecoder()
    private var outbox: [OutboundMessage] = []
    private var sendInProgress = false
    private var dragPumpScheduled = false
    private var lastDragSendUptime: UInt64 = 0
    private var heartbeat: DispatchSourceTimer?
    private var lastReceived = ProcessInfo.processInfo.systemUptime
    private var cancelled = false

    /// Enough for every message before authentication.
    static let maximumUntrustedFrameSize = 16 * 1_024
    private static let minimumDragSendIntervalNanoseconds: UInt64 = 8_333_333
    private static let dragEventTypes: Set<CGEventType> = [
        .leftMouseDragged,
        .rightMouseDragged,
        .otherMouseDragged
    ]

    /// What reports the touches of a three-finger drag, between its movements.
    private static let touchEventTypes: Set<UInt32> = [
        UInt32(NSEvent.EventType.gesture.rawValue),
        UInt32(NSEvent.EventType.pressure.rawValue),
        UInt32(NSEvent.EventType.directTouch.rawValue)
    ]

    /// Which messages may pass others while a drag waits for its turn.
    private enum Order {
        /// Presses, releases, keys and everything else never change places.
        case strict
        /// Sent at most 120 times per second; the movements which wait are added together.
        case drag
        /// Keeps its place, but a later movement may join an earlier one across it.
        case touch
        /// Receipts, heartbeat and sound: nothing depends on their place in the queue.
        case free
        /// Camera images: only when nothing else waits, so that they never delay a key.
        case background
    }

    private struct OutboundMessage {
        let kind: WireKind
        var payload: Data
        let finishAfterSending: Bool
        let completion: (() -> Void)?
        let order: Order
        let created: TimeInterval = ProcessInfo.processInfo.systemUptime

        init(kind: WireKind, payload: Data, finishAfterSending: Bool, completion: (() -> Void)?) {
            self.kind = kind
            self.payload = payload
            self.finishAfterSending = finishAfterSending
            self.completion = completion
            order = finishAfterSending ? .strict : PeerConnection.order(of: kind, payload)
        }
    }

    private static func order(of kind: WireKind, _ payload: Data) -> Order {
        switch kind {
        case .videoReceived, .videoKeyFrameRequest, .ping, .pong, .microphone:
            return .free
        case .cameraFrame:
            return .background
        case .inputEvent:
            guard let event = CGEvent(withDataAllocator: nil, data: payload as CFData) else { return .strict }
            if dragEventTypes.contains(event.type) { return .drag }
            return touchEventTypes.contains(event.type.rawValue) ? .touch : .strict
        default:
            return .strict
        }
    }

    init(endpoint: NWEndpoint, parameters: NWParameters = NetworkSupport.tcpParameters(), callbackQueue: DispatchQueue? = nil,
         isTrusted: Bool = true) {
        self.endpoint = endpoint
        if !isTrusted { decoder.maximumFrameSize = Self.maximumUntrustedFrameSize }
        requiredInterface = parameters.requiredInterface
        connection = NWConnection(to: endpoint, using: parameters)
        queue = callbackQueue ?? DispatchQueue(
            label: "com.desklink.peer.\(id.uuidString)",
            qos: .userInteractive, autoreleaseFrequency: .workItem
        )
    }

    init(acceptedConnection: NWConnection, queue: DispatchQueue? = nil) {
        endpoint = acceptedConnection.endpoint
        requiredInterface = nil
        connection = acceptedConnection
        decoder.maximumFrameSize = Self.maximumUntrustedFrameSize
        self.queue = queue ?? DispatchQueue(
            label: "com.desklink.peer.\(id.uuidString)",
            qos: .userInteractive, autoreleaseFrequency: .workItem
        )
    }

    /// Call on the callback queue, once the other Mac has proven that it has the key.
    func trust() { decoder.maximumFrameSize = AppConstants.maximumFrameSize }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onStateChange?(.ready(path: NetworkSupport.pathDescription(
                    self.connection.currentPath,
                    preferredInterface: self.requiredInterface
                )))
                self.receiveNextChunk()
            case .waiting(let error):
                if Self.isRefusal(error) { self.refused = true }
                self.onStateChange?(.waiting(error.localizedDescription))
            case .failed(let error):
                if Self.isRefusal(error) { self.refused = true }
                self.onStateChange?(.failed(error.localizedDescription))
            case .cancelled:
                self.cancelled = true
                self.heartbeat?.cancel(); self.heartbeat = nil
                self.decoder.reset()
                self.discardOutbox()
                self.onStateChange?(.cancelled)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private static func isRefusal(_ error: NWError) -> Bool {
        switch error {
        case .posix(.ECONNREFUSED): return true
        // A peer which dozes off mid-handshake just closes or times out.
        case .tls(let status): return status != errSSLClosedAbort && status != errSSLClosedNoNotify
        default: return false
        }
    }

    func send(
        kind: WireKind,
        payload: Data = Data(),
        completion: (() -> Void)? = nil
    ) {
        queue.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            self.enqueue(
                OutboundMessage(
                    kind: kind,
                    payload: payload,
                    finishAfterSending: false,
                    completion: completion
                )
            )
        }
    }

    func sendAndFinish(kind: WireKind, payload: Data = Data(), completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            self.enqueue(
                OutboundMessage(
                    kind: kind,
                    payload: payload,
                    finishAfterSending: true,
                    completion: completion
                )
            )
        }
    }

    func cancel() {
        connection.cancel()
    }

    /// Start only AFTER authentication; liveness is bidirectional even while
    /// keyboard and video content are idle. No wake packets/recapture on a timer.
    func enableHeartbeat() {
        queue.async { [weak self] in
            guard let self, !self.cancelled, self.heartbeat == nil else { return }
            self.lastReceived = ProcessInfo.processInfo.systemUptime
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 2, repeating: 2)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                if ProcessInfo.processInfo.systemUptime - self.lastReceived > 8 {
                    self.heartbeat?.cancel(); self.heartbeat = nil
                    self.onStateChange?(.failed("The network stopped responding for more than eight seconds."))
                    self.connection.cancel()
                } else { self.send(kind: .ping) }
            }
            self.heartbeat = timer
            timer.resume()
        }
    }

    /// The route left the list. Ask now, instead of noticing the silence eight seconds later.
    func expectAnswer(within limit: TimeInterval) {
        queue.async { [weak self] in
            guard let self, !self.cancelled, self.heartbeat != nil else { return }
            let asked = ProcessInfo.processInfo.systemUptime
            self.send(kind: .ping)
            self.queue.asyncAfter(deadline: .now() + limit) { [weak self] in
                guard let self, !self.cancelled, self.heartbeat != nil, self.lastReceived < asked else { return }
                self.heartbeat?.cancel(); self.heartbeat = nil
                self.onStateChange?(.failed("The route disappeared and the other Mac didn't respond."))
                self.connection.cancel()
            }
        }
    }

    private func discardOutbox() {
        let pending = outbox
        outbox.removeAll()
        pending.forEach { $0.completion?() }
    }

    private func receiveNextChunk() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1_024) { [weak self] data, _, isComplete, error in
            guard let self else { return }

            if let data, !data.isEmpty {
                do {
                    for frame in try self.decoder.append(data) {
                        self.lastReceived = ProcessInfo.processInfo.systemUptime
                        if self.heartbeat != nil, frame.kind == .ping { self.send(kind: .pong) }
                        else if frame.kind != .pong { self.onFrame?(frame) }
                    }
                } catch {
                    self.onStateChange?(.failed(error.localizedDescription))
                    self.connection.cancel()
                    return
                }
            }

            if let error {
                self.onStateChange?(.failed(error.localizedDescription))
                self.connection.cancel()
                return
            }

            if isComplete {
                self.remoteClosed = true
                self.connection.cancel()
            } else {
                self.receiveNextChunk()
            }
        }
    }

    private func enqueue(_ message: OutboundMessage) {
        guard !cancelled else { message.completion?(); return }
        if !merge(message) { outbox.append(message) }
        pumpSendQueue()
    }

    /// Adds a movement to one which is still waiting, so that a slow network or the
    /// limit of drags per second never form a queue. Looks past receipts and touches:
    /// they arrive between any two movements and would otherwise prevent every addition.
    private func merge(_ message: OutboundMessage) -> Bool {
        guard message.completion == nil, !message.finishAfterSending,
              message.kind == .pointerMove || message.order == .drag,
              let index = outbox.lastIndex(where: {
                  $0.order != .free && $0.order != .background && !(message.order == .drag && $0.order == .touch)
              }) else { return false }
        let previous = outbox[index]
        guard previous.completion == nil, !previous.finishAfterSending else { return false }
        if message.kind == .pointerMove {
            guard previous.kind == .pointerMove,
                  let older = PointerMoveMessage(data: previous.payload),
                  let newer = PointerMoveMessage(data: message.payload),
                  let merged = older.merged(with: newer) else { return false }
            outbox[index].payload = merged.encoded
        } else {
            guard let merged = Self.mergedDragPayload(previous: previous, newer: message) else { return false }
            outbox[index].payload = merged
        }
        return true
    }

    private func pumpSendQueue() {
        guard !sendInProgress, !outbox.isEmpty else { return }

        // Without anything else to send, the first is a camera image.
        var next = outbox.firstIndex { $0.order != .background } ?? 0
        if outbox[next].order == .drag {
            let now = DispatchTime.now().uptimeNanoseconds
            let elapsed = now >= lastDragSendUptime
                ? now - lastDragSendUptime
                : Self.minimumDragSendIntervalNanoseconds
            if lastDragSendUptime != 0,
               elapsed < Self.minimumDragSendIntervalNanoseconds {
                if !dragPumpScheduled {
                    dragPumpScheduled = true
                    let remaining = Self.minimumDragSendIntervalNanoseconds - elapsed
                    queue.asyncAfter(
                        deadline: .now() + .nanoseconds(Int(remaining))
                    ) { [weak self] in
                        guard let self else { return }
                        self.dragPumpScheduled = false
                        self.pumpSendQueue()
                    }
                }
                // The main Mac sends no more video until its receipts arrive.
                guard let free = outbox.firstIndex(where: { $0.order == .free })
                        ?? outbox.firstIndex(where: { $0.order == .background }) else { return }
                next = free
            }
        }

        let message = outbox.remove(at: next)
        if message.kind == .microphone,
           ProcessInfo.processInfo.systemUptime - message.created > 0.12 {
            message.completion?()
            pumpSendQueue()
            return
        }
        let data = WireFrame(kind: message.kind, payload: message.payload).encoded()
        if message.order == .drag {
            lastDragSendUptime = DispatchTime.now().uptimeNanoseconds
        }
        sendInProgress = true

        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else {
                message.completion?()
                return
            }
            self.queue.async {
                self.sendInProgress = false

                if let error {
                    self.discardOutbox()
                    self.onStateChange?(.failed(error.localizedDescription))
                    self.connection.cancel()
                    message.completion?()
                    return
                }

                if message.finishAfterSending {
                    self.discardOutbox()
                    self.connection.cancel()
                    message.completion?()
                    return
                }

                message.completion?()
                self.pumpSendQueue()
            }
        })
    }

    deinit { heartbeat?.cancel() }

    private static func mergedDragPayload(
        previous: OutboundMessage,
        newer: OutboundMessage
    ) -> Data? {
        guard previous.kind == .inputEvent,
              newer.kind == .inputEvent,
              let previousEvent = CGEvent(
                  withDataAllocator: nil,
                  data: previous.payload as CFData
              ),
              let newerEvent = CGEvent(
                  withDataAllocator: nil,
                  data: newer.payload as CFData
              ),
              previousEvent.type == newerEvent.type,
              dragEventTypes.contains(newerEvent.type),
              previousEvent.getIntegerValueField(.mouseEventButtonNumber) ==
                  newerEvent.getIntegerValueField(.mouseEventButtonNumber) else {
            return nil
        }

        newerEvent.setIntegerValueField(
            .mouseEventDeltaX,
            value: clampedSum(
                previousEvent.getIntegerValueField(.mouseEventDeltaX),
                newerEvent.getIntegerValueField(.mouseEventDeltaX)
            )
        )
        newerEvent.setIntegerValueField(
            .mouseEventDeltaY,
            value: clampedSum(
                previousEvent.getIntegerValueField(.mouseEventDeltaY),
                newerEvent.getIntegerValueField(.mouseEventDeltaY)
            )
        )
        return newerEvent.data as Data?
    }

    private static func clampedSum(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = lhs.addingReportingOverflow(rhs)
        guard overflow else { return sum }
        return rhs >= 0 ? .max : .min
    }
}
