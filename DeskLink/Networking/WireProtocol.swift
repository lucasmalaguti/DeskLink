import Foundation

enum WireKind: UInt8 {
    case hello = 1
    case helloAcknowledgement = 2
    case inputEvent = 3
    case releaseAll = 4
    case goodbye = 5
    case error = 6
    case pointerMove = 7
    case scroll = 8
    case videoConfiguration = 9
    case videoFrame = 10
    case videoStatus = 11
    case videoError = 12
    case dragDiagnostic = 13
    case powerState = 14
    case wake = 15
    case suspendInput = 16
    case microphone = 17
    case microphoneStatus = 18
    case ping = 19
    case pong = 20
    // Sent only to a main Mac which announced videoReceipts; older ones reject unknown kinds.
    case videoReceived = 21
    case videoKeyFrameRequest = 22
    // The companion's camera, only between two Macs which both announced it.
    case cameraOffer = 23
    case cameraStatus = 24
    case cameraFrame = 25
    case cameraReceived = 26
    // The first connection, before there is a key. See Pairing.
    case pairingStart = 27
    case pairingReply = 28
    case pairingConfirmation = 29
    case pairingResult = 30
    case pairingRefused = 31
    // Only to a Mac which announced its version. See Updater.
    case update = 32
}

struct HelloMessage: Codable {
    let protocolVersion: Int
    let deviceName: String
    let displayRequest: DisplayRequest
    var trustedSecret: Data? = nil
    var clientID: String? = nil
    var resumeToken: String? = nil
    /// Set only for a connection the user asked for, never by automatic recovery.
    var wake: Bool? = nil
    /// This client confirms every video frame and asks for complete ones when needed.
    var videoReceipts: Bool? = nil
    /// This companion understands the camera messages. Says nothing about using them.
    var camera: Bool? = nil
    /// Wi-Fi in place of the saved cable. A main Mac which is still waking answers "wait",
    /// because its cable is only listed again once it is up.
    var insteadOfCable: Bool? = nil
    /// From versions which can be updated together with the other Mac.
    var appVersion: String? = nil
}

struct HelloAcknowledgement: Codable {
    let accepted: Bool
    let message: String
    var receiverID: String? = nil
    var trustedSecret: Data? = nil
    var wakeAddresses: [String]? = nil
    var resumeToken: String? = nil
    var retryable: Bool? = nil
    var microphoneSupported: Bool? = nil
    /// The request was honored but the main Mac is not ready yet: ask again shortly.
    var waking: Bool? = nil
    var videoReceipts: Bool? = nil
    var camera: Bool? = nil
    var appVersion: String? = nil
}

enum RemotePowerState: String, Codable {
    case awake, displaysAsleep, systemAsleep
}

struct WireFrame {
    let kind: WireKind
    let payload: Data

    func encoded() -> Data {
        let bodySize = 1 + payload.count
        var length = UInt32(bodySize).bigEndian
        var result = Data(bytes: &length, count: MemoryLayout<UInt32>.size)
        result.append(kind.rawValue)
        result.append(payload)
        return result
    }
}

struct PointerMoveMessage {
    let eventType: UInt32
    let deltaX: Int32
    let deltaY: Int32
    let flags: UInt64
    let button: UInt32

    var encoded: Data {
        var result = Data()
        result.reserveCapacity(24)
        result.appendBigEndian(eventType)
        result.appendBigEndian(UInt32(bitPattern: deltaX))
        result.appendBigEndian(UInt32(bitPattern: deltaY))
        result.appendBigEndian(flags)
        result.appendBigEndian(button)
        return result
    }

    init(eventType: UInt32, deltaX: Int32, deltaY: Int32, flags: UInt64, button: UInt32) {
        self.eventType = eventType
        self.deltaX = deltaX
        self.deltaY = deltaY
        self.flags = flags
        self.button = button
    }

    init?(data: Data) {
        guard data.count == 24 else { return nil }
        eventType = data.uint32(at: 0)
        deltaX = Int32(bitPattern: data.uint32(at: 4))
        deltaY = Int32(bitPattern: data.uint32(at: 8))
        flags = data.uint64(at: 12)
        button = data.uint32(at: 20)
    }

    func merged(with newer: PointerMoveMessage) -> PointerMoveMessage? {
        guard eventType == newer.eventType,
              flags == newer.flags,
              button == newer.button else {
            return nil
        }

        return PointerMoveMessage(
            eventType: eventType,
            deltaX: Self.clampedSum(deltaX, newer.deltaX),
            deltaY: Self.clampedSum(deltaY, newer.deltaY),
            flags: flags,
            button: button
        )
    }

    private static func clampedSum(_ lhs: Int32, _ rhs: Int32) -> Int32 {
        let sum = Int64(lhs) + Int64(rhs)
        return Int32(clamping: sum)
    }
}

struct ScrollMessage {
    let lineDelta1: Int32
    let lineDelta2: Int32
    let lineDelta3: Int32
    let pointDelta1: Int32
    let pointDelta2: Int32
    let pointDelta3: Int32
    let fixedDelta1: Double
    let fixedDelta2: Double
    let fixedDelta3: Double
    let phase: UInt32
    let momentumPhase: UInt32
    let isContinuous: UInt32
    let flags: UInt64

    var encoded: Data {
        var result = Data()
        result.reserveCapacity(68)
        result.appendBigEndian(UInt32(bitPattern: lineDelta1))
        result.appendBigEndian(UInt32(bitPattern: lineDelta2))
        result.appendBigEndian(UInt32(bitPattern: lineDelta3))
        result.appendBigEndian(UInt32(bitPattern: pointDelta1))
        result.appendBigEndian(UInt32(bitPattern: pointDelta2))
        result.appendBigEndian(UInt32(bitPattern: pointDelta3))
        result.appendBigEndian(fixedDelta1.bitPattern)
        result.appendBigEndian(fixedDelta2.bitPattern)
        result.appendBigEndian(fixedDelta3.bitPattern)
        result.appendBigEndian(phase)
        result.appendBigEndian(momentumPhase)
        result.appendBigEndian(isContinuous)
        result.appendBigEndian(flags)
        return result
    }

    init(
        lineDelta1: Int32,
        lineDelta2: Int32,
        lineDelta3: Int32,
        pointDelta1: Int32,
        pointDelta2: Int32,
        pointDelta3: Int32,
        fixedDelta1: Double,
        fixedDelta2: Double,
        fixedDelta3: Double,
        phase: UInt32,
        momentumPhase: UInt32,
        isContinuous: UInt32,
        flags: UInt64
    ) {
        self.lineDelta1 = lineDelta1
        self.lineDelta2 = lineDelta2
        self.lineDelta3 = lineDelta3
        self.pointDelta1 = pointDelta1
        self.pointDelta2 = pointDelta2
        self.pointDelta3 = pointDelta3
        self.fixedDelta1 = fixedDelta1
        self.fixedDelta2 = fixedDelta2
        self.fixedDelta3 = fixedDelta3
        self.phase = phase
        self.momentumPhase = momentumPhase
        self.isContinuous = isContinuous
        self.flags = flags
    }

    init?(data: Data) {
        guard data.count == 68 else { return nil }
        lineDelta1 = Int32(bitPattern: data.uint32(at: 0))
        lineDelta2 = Int32(bitPattern: data.uint32(at: 4))
        lineDelta3 = Int32(bitPattern: data.uint32(at: 8))
        pointDelta1 = Int32(bitPattern: data.uint32(at: 12))
        pointDelta2 = Int32(bitPattern: data.uint32(at: 16))
        pointDelta3 = Int32(bitPattern: data.uint32(at: 20))
        fixedDelta1 = Double(bitPattern: data.uint64(at: 24))
        fixedDelta2 = Double(bitPattern: data.uint64(at: 32))
        fixedDelta3 = Double(bitPattern: data.uint64(at: 40))
        phase = data.uint32(at: 48)
        momentumPhase = data.uint32(at: 52)
        isContinuous = data.uint32(at: 56)
        flags = data.uint64(at: 60)
    }
}

enum WireProtocolError: LocalizedError {
    case frameTooLarge(Int)
    case unknownMessage(UInt8)

    var errorDescription: String? {
        switch self {
        case .frameTooLarge(let size):
            return "Invalid network frame (\(size) bytes)."
        case .unknownMessage(let kind):
            return "Unknown message type: \(kind)."
        }
    }
}

final class FrameDecoder {
    private var buffer = Data()
    /// Lower until the other Mac has proven who it is.
    var maximumFrameSize = AppConstants.maximumFrameSize

    var bufferedByteCount: Int { buffer.count }

    func reset() { buffer = Data() }

    func append(_ data: Data) throws -> [WireFrame] {
        buffer.append(data)
        // Data.removeFirst advances the slice's startIndex but can keep ALL
        // consumed bytes allocated. A long video session used to grow with the
        // total traffic received, even when this buffer was logically empty.
        defer {
            if buffer.isEmpty {
                buffer = Data()
            } else if buffer.startIndex != 0 {
                // Data(slice) can share the old backing allocation. Copy only
                // the incomplete tail, explicitly, and start again at zero.
                buffer = buffer.withUnsafeBytes { Data($0) }
            }
        }
        var frames: [WireFrame] = []

        while buffer.count >= 5 {
            let length = Int(buffer.prefix(4).reduce(UInt32(0)) { partial, byte in
                (partial << 8) | UInt32(byte)
            })

            guard length > 0, length <= maximumFrameSize else {
                reset()
                throw WireProtocolError.frameTooLarge(length)
            }
            guard buffer.count >= 4 + length else {
                break
            }

            let kindByte = buffer[buffer.index(buffer.startIndex, offsetBy: 4)]
            guard let kind = WireKind(rawValue: kindByte) else {
                reset()
                throw WireProtocolError.unknownMessage(kindByte)
            }

            // A delivered frame must not retain the rest of a network batch.
            let payload = buffer.withUnsafeBytes { bytes in
                Data(bytes: bytes.baseAddress!.advanced(by: 5), count: length - 1)
            }
            frames.append(WireFrame(kind: kind, payload: payload))
            buffer.removeFirst(4 + length)
        }

        return frames
    }
}

extension JSONEncoder {
    static let deskLink = JSONEncoder()
}

extension JSONDecoder {
    static let deskLink = JSONDecoder()
}

private extension Data {
    mutating func appendBigEndian(_ value: UInt32) {
        var value = value.bigEndian
        Swift.withUnsafeBytes(of: &value) { append(contentsOf: $0) }
    }

    mutating func appendBigEndian(_ value: UInt64) {
        var value = value.bigEndian
        Swift.withUnsafeBytes(of: &value) { append(contentsOf: $0) }
    }

    func uint32(at offset: Int) -> UInt32 {
        self[offset..<(offset + 4)].reduce(UInt32(0)) { partial, byte in
            (partial << 8) | UInt32(byte)
        }
    }

    func uint64(at offset: Int) -> UInt64 {
        self[offset..<(offset + 8)].reduce(UInt64(0)) { partial, byte in
            (partial << 8) | UInt64(byte)
        }
    }
}
