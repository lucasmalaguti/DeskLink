import CoreGraphics
import Foundation
import Network

// A long drag, the video receipts and the keyboard share one connection from the companion.
// Real PeerConnection and TLS on loopback; events are only built and read, never posted.
enum PairingStore { static let receiverID = "drag-test-only" }

@main enum DragTransportIntegration {
    static let keys = [("drag-test", Data(repeating: 0x31, count: 32))]
    static let mainMacQueue = DispatchQueue(label: "drag-test.mainMac", qos: .userInteractive)
    static let hand = DispatchQueue(label: "drag-test.hand", qos: .userInteractive)
    static let video = DispatchQueue(label: "drag-test.video", qos: .userInteractive)
    static let events = 480
    /// With three fingers macOS also reports the touches, between the movements.
    static let threeFingers = CommandLine.arguments.contains("three-fingers")
    /// The webcam in use at the same time, on the same connection and in the same direction.
    static let webcam = CommandLine.arguments.contains("camera")
    static var cameraImages = 0, priority: [WireKind]? = []
    static var listener: NWListener?, mainMac: PeerConnection?, companion: PeerConnection?
    static var checks = 0

    // Main Mac side, all on mainMacQueue.
    static var dragLags: [Double] = [], order: [String] = [], drags = 0, touches = 0, sounds = 0, distance = 0
    static var moves = 0, movedBy = 0, distanceAtKey: Int?
    static var departures: [Double] = [], receiptLags: [Double] = [], skipped = 0, sent = 0
    static let lock = NSLock()
    static var made: [Double] = [] // When each event left the hand; protected by lock.

    static func now() -> Double { ProcessInfo.processInfo.systemUptime }
    static func check(_ value: Bool, _ label: String) {
        guard value else { print("FAIL: \(label)"); exit(1) }
        checks += 1
        print("PASS: \(label)"); fflush(stdout)
    }

    static func event(_ type: CGEventType, delta: Int64 = 0) -> Data {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .left)!
        event.setIntegerValueField(.mouseEventDeltaX, value: delta)
        return event.data! as Data
    }

    static func key() -> Data {
        CGEvent(keyboardEventSource: nil, virtualKey: 56, keyDown: true)!.data! as Data
    }

    static let gesture = CGEventType(rawValue: 29)!
    static func touch() -> Data {
        let event = CGEvent(source: nil)!
        event.type = gesture
        return event.data! as Data
    }

    static func main() {
        let parameters = NetworkSupport.tcpParameters(keys: keys)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try! NWListener(using: parameters)
        listener!.newConnectionHandler = { connection in
            let peer = PeerConnection(acceptedConnection: connection, queue: mainMacQueue)
            peer.trust() // As after authentication.
            mainMac = peer
            peer.onFrame = { receive($0) }
            peer.onStateChange = { if case .ready = $0 { queueEverythingAtOnce() } }
            peer.start()
        }
        listener!.stateUpdateHandler = { state in
            guard case .ready = state, let port = listener!.port else { return }
            // As ClientController does: the connection works on the main queue.
            let peer = PeerConnection(endpoint: .hostPort(host: "127.0.0.1", port: port),
                                      parameters: NetworkSupport.tcpParameters(keys: keys), callbackQueue: .main)
            companion = peer
            // The receipt leaves after the two halves are joined, about 5 ms later.
            peer.onFrame = { frame in
                if frame.kind == .videoFrame { video.asyncAfter(deadline: .now() + 0.005) { peer.send(kind: .videoReceived) } }
            }
            peer.start()
        }
        listener!.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { check(false, "The test ends in time") }
        dispatchMain()
    }

    static var arrived: [String]? = []

    /// All of these are waiting before the first one leaves, so the order is exact.
    static func queueEverythingAtOnce() {
        DispatchQueue.main.async {
            let peer = companion!
            peer.send(kind: .inputEvent, payload: event(.leftMouseDragged, delta: 1)) // Leaves at once.
            peer.send(kind: .inputEvent, payload: event(.leftMouseDragged, delta: 1)) // Waits for its turn.
            peer.send(kind: .videoReceived)
            peer.send(kind: .inputEvent, payload: touch())
            peer.send(kind: .inputEvent, payload: event(.leftMouseDragged, delta: 1)) // Joins the second.
            peer.send(kind: .inputEvent, payload: key())
            peer.send(kind: .inputEvent, payload: event(.leftMouseDragged, delta: 1)) // Never before the key.
            peer.send(kind: .inputEvent, payload: event(.rightMouseDragged, delta: 1)) // Another button.
            peer.send(kind: .microphone, payload: Data([1]))
            peer.send(kind: .inputEvent, payload: event(.leftMouseUp))
            peer.send(kind: .suspendInput)
        }
    }

    /// Camera images which wait are passed by everything else, in both senses of the word.
    static func queueCameraFirst() {
        DispatchQueue.main.async {
            let peer = companion!
            peer.send(kind: .wake) // Leaves at once.
            peer.send(kind: .cameraFrame, payload: Data(repeating: 1, count: 300_000))
            peer.send(kind: .cameraFrame, payload: Data(repeating: 2, count: 30_000))
            peer.send(kind: .inputEvent, payload: key())
            peer.send(kind: .videoReceived)
            peer.send(kind: .suspendInput)
        }
    }

    static func name(_ frame: WireFrame) -> String {
        guard frame.kind == .inputEvent, let event = CGEvent(withDataAllocator: nil, data: frame.payload as CFData) else {
            return frame.kind == .videoReceived ? "receipt" : frame.kind == .microphone ? "sound" : "?"
        }
        switch event.type {
        case .leftMouseDragged: return "left \(event.getIntegerValueField(.mouseEventDeltaX))"
        case .rightMouseDragged: return "right \(event.getIntegerValueField(.mouseEventDeltaX))"
        case .leftMouseUp: return "up"
        case gesture: return "touch"
        default: return "key"
        }
    }

    /// 120 images per second, at most three on their way, and a hand moving at 120 Hz.
    static func begin() {
        let picture = Data(repeating: 7, count: 30_000)
        // Ordinary movements which wait for the network, with a receipt after each one.
        DispatchQueue.main.async {
            for _ in 0..<20 {
                let move = PointerMoveMessage(eventType: CGEventType.mouseMoved.rawValue, deltaX: 1, deltaY: 0, flags: 0, button: 0)
                companion?.send(kind: .pointerMove, payload: move.encoded)
                companion?.send(kind: .videoReceived)
            }
        }
        Thread.detachNewThread {
            Thread.current.qualityOfService = .userInteractive
            let start = now() + 0.2
            for index in 0..<events {
                let wait = start + Double(index) / 120 - now()
                if wait > 0 { usleep(UInt32(wait * 1e6)) }
                mainMacQueue.async {
                    guard departures.count < 3 else { skipped += 1; return }
                    departures.append(now()); sent += 1
                    mainMac?.send(kind: .videoFrame, payload: picture)
                }
            }
        }
        if webcam {
            // 30 images per second and 8 Mbit/s, with a large complete one every second.
            Thread.detachNewThread {
                for index in 0..<120 {
                    companion?.send(kind: .cameraFrame, payload: Data(repeating: 3, count: index % 30 == 0 ? 300_000 : 33_000))
                    usleep(33_333)
                }
            }
        }
        Thread.detachNewThread {
            Thread.current.qualityOfService = .userInteractive
            companion?.send(kind: .inputEvent, payload: event(.leftMouseDown))
            let start = now() + 0.2
            for index in 0..<events {
                let wait = start + Double(index) / 120 - now()
                if wait > 0 { usleep(UInt32(wait * 1e6)) }
                if index == events / 2 { companion?.send(kind: .inputEvent, payload: key()) }
                lock.lock(); made.append(now()); lock.unlock()
                companion?.send(kind: .inputEvent, payload: event(.leftMouseDragged, delta: 1))
                if threeFingers { companion?.send(kind: .inputEvent, payload: touch()) }
                companion?.send(kind: .microphone, payload: Data([1]))
            }
            companion?.send(kind: .inputEvent, payload: event(.leftMouseUp))
            companion?.send(kind: .releaseAll)
        }
    }

    static func receive(_ frame: WireFrame) {
        if let first = arrived {
            guard frame.kind == .suspendInput else { arrived = first + [name(frame)]; return }
            check(first == ["left 1", "receipt", "sound", "left 2", "touch", "key", "left 1", "right 1", "up"],
                  "Only receipts and sound pass a waiting drag; nothing crosses a key or another button \(first)")
            arrived = nil
            return webcam ? queueCameraFirst() : begin()
        }
        if webcam, let first = priority {
            priority = first + [frame.kind]
            guard priority!.count == 6 else { return }
            check(priority == [.wake, .inputEvent, .videoReceived, .suspendInput, .cameraFrame, .cameraFrame],
                  "Keys and receipts pass camera images which were waiting \(priority!)")
            priority = nil
            return begin()
        }
        switch frame.kind {
        case .videoReceived:
            if !departures.isEmpty { receiptLags.append((now() - departures.removeFirst()) * 1000) }
        case .inputEvent:
            guard let event = CGEvent(withDataAllocator: nil, data: frame.payload as CFData) else { return check(false, "Events arrive intact") }
            switch event.type {
            case .leftMouseDown: order.append("down")
            case .leftMouseUp: order.append("up")
            case gesture: touches += 1
            case .keyDown, .flagsChanged: distanceAtKey = distance
            default:
                if order.last != "drag" { order.append("drag") }
                drags += 1
                distance += Int(event.getIntegerValueField(.mouseEventDeltaX))
                lock.lock(); let left = made[min(distance, made.count) - 1]; lock.unlock()
                dragLags.append((now() - left) * 1000)
            }
        case .microphone: sounds += 1
        case .cameraFrame: cameraImages += 1
        case .pointerMove: moves += 1; movedBy += PointerMoveMessage(data: frame.payload).map { Int($0.deltaX) } ?? 0
        case .releaseAll:
            order.append("release")
            mainMacQueue.asyncAfter(deadline: .now() + 0.3) { conclude() }
        default: break
        }
    }

    static func conclude() {
        func summary(_ values: [Double]) -> (Double, Double) { let s = values.sorted(); return (s[s.count / 2], s.last!) }
        let hand = summary(dragLags), receipt = summary(receiptLags)
        print(threeFingers ? "Three fingers" : "One finger", webcam ? "with camera" : "", String(format: "measured: drag %.0f ms (worst %.0f), %d messages; receipt %.0f ms (worst %.0f); images sent %d of %d",
                     hand.0, hand.1, drags, receipt.0, receipt.1, sent, events))
        check(order == ["down", "drag", "up", "release"], "Press, movement, release and the end arrive in this order \(order)")
        check(distance == events && touches == (threeFingers ? events : 0), "No movement or touch is lost or repeated (\(distance), \(touches))")
        check(distanceAtKey == events / 2, "A key pressed during the drag keeps its exact place (\(distanceAtKey ?? -1))")
        check(sounds == events, "The microphone is not interrupted by a drag (\(sounds))")
        check(movedBy == 20 && moves < 10, "Ordinary movements which wait are added together (\(moves) messages for 20)")
        check(receipt.0 < 15 && receipt.1 < 60, "Video receipts do not wait for the drag")
        check(hand.0 < 20 && hand.1 < 60, "The window follows the hand until the end")
        check(sent > events * 9 / 10, "The video keeps its rate during a long drag")
        if webcam { check(cameraImages > 100, "The camera keeps its rate during the drag (\(cameraImages))") }
        print("PASS: \(checks) drag transport checks; no event was injected")
        exit(0)
    }
}
