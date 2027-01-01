import AVFoundation
import CoreVideo
import Foundation
import VideoToolbox

// Production CameraReceiver, CameraDecoder and the encoder's real settings, with a
// simulated virtual camera. No camera is opened and no permission is requested.
final class FakeCamera: VirtualCamera {
    private let lock = NSLock()
    private var queue: DispatchQueue?
    private var installed = true, taken = false, readers = 0, open_ = false
    private var closedAt: UInt64 = 0
    private(set) var openedByReader: UInt64 = 0
    private(set) var pauses: [(phase: Double, length: Double)] = []
    private(set) var shown: [CVPixelBuffer] = []
    private(set) var opens = 0, finds = 0
    var refuses = false
    /// As the TetherCam: takes ten images after the last app leaves, then none.
    var name = VirtualCameraModel.obs.name, takesOnlyWhileInUse = false, stuck = false
    private var waiting = 0
    private(set) var refused = 0
    var onUseChange: ((UInt64) -> Void)?

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    private static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    func set(installed: Bool? = nil, taken: Bool? = nil, readers: Int? = nil, notify: Bool = true) {
        let (changed, target): (Bool, DispatchQueue?) = locked {
            if let installed { self.installed = installed }
            if let taken { self.taken = taken }
            let before = self.readers > 0
            if let readers { self.readers = readers }
            if !before, self.readers > 0 { openedByReader = Self.now() }
            return (before != (self.readers > 0), queue)
        }
        let time = Self.now()
        if changed, notify { target?.async { self.onUseChange?(time) } }
    }
    func resetCounts() { locked { pauses = []; shown = []; opens = 0; finds = 0; refused = 0 } }

    var isTaken: Bool { locked { taken } }
    func find(on queue: DispatchQueue) -> Bool { locked { finds += 1; self.queue = installed ? queue : nil; return installed } }
    func forget() { close(); locked { queue = nil } }
    var isInUse: Bool {
        // The real one takes about 2 ms to notice that this app left.
        locked { readers > 0 || open_ || Self.now() - closedAt < 1_500_000 }
    }
    var isOpen: Bool { locked { open_ } }
    func open() -> Bool {
        locked {
            guard !refuses else { return false }
            if !open_, closedAt > openedByReader, readers > 0, !shown.isEmpty {
                pauses.append((Double((closedAt - openedByReader) % 16_666_667) / 1e6, Double(Self.now() - closedAt) / 1e6))
            }
            open_ = true; opens += 1; waiting = 0
            return true
        }
    }
    func close() { locked { if open_ { open_ = false; closedAt = Self.now() } } }
    func show(_ image: CVPixelBuffer) -> Bool {
        locked {
            guard open_ else { return false }
            if takesOnlyWhileInUse {
                waiting = readers > 0 && !stuck ? 0 : waiting + 1
                guard waiting <= 10 else { refused += 1; return false }
            }
            shown.append(image)
            return true
        }
    }
    var shownCount: Int { locked { shown.count } }
}

@main enum CameraIntegration {
    static var checks = 0
    static func check(_ value: Bool, _ label: String) {
        guard value else { print("FAIL: \(label)"); exit(1) }
        checks += 1; print("PASS: \(label)"); fflush(stdout)
    }
    static func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    static func until(_ label: String, seconds: Double = 3, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !condition(), Date() < end { wait(0.01) }
        check(condition(), label)
    }

    /// Grey, with a bright square which moves one step per image.
    static func picture(_ step: Int, _ format: CameraFormat) -> CVPixelBuffer {
        let pool = VideoHalves.makePool(width: format.width, height: format.height)!, image = VideoHalves.makeBuffer(from: pool)!
        CVPixelBufferLockBaseAddress(image, [])
        for plane in 0..<2 {
            memset(CVPixelBufferGetBaseAddressOfPlane(image, plane)!, plane == 0 ? 60 : 128,
                   CVPixelBufferGetBytesPerRowOfPlane(image, plane) * CVPixelBufferGetHeightOfPlane(image, plane))
        }
        let row = CVPixelBufferGetBytesPerRowOfPlane(image, 0), side = format.width / 10
        for y in side..<(2 * side) { memset(CVPixelBufferGetBaseAddressOfPlane(image, 0)! + y * row + step * side, 200, side) }
        CVPixelBufferUnlockBaseAddress(image, [])
        return image
    }
    static func brightness(_ image: CVPixelBuffer, _ x: Double, _ y: Double) -> Int {
        CVPixelBufferLockBaseAddress(image, .readOnly); defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        let row = Int(y * Double(CVPixelBufferGetHeight(image))) * CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        return Int(CVPixelBufferGetBaseAddressOfPlane(image, 0)!.load(fromByteOffset: row + Int(x * Double(CVPixelBufferGetWidth(image))), as: UInt8.self))
    }

    static func encode(_ quality: VideoQualityProfile, count: Int, keyFrameAt: Set<Int> = [0]) -> [Data] {
        let format = CameraFormat(quality: quality)
        let encoder = try! VideoCompressor(CameraCapture.settings(for: format))
        let lock = NSLock()
        var packets: [Int: Data] = [:]
        encoder.onOutcome = { index, outcome in
            guard case .image(let sample, _, let sets) = outcome else { return }
            lock.lock(); packets[index] = CameraPacket(parameterSets: sets, sample: sample).encoded; lock.unlock()
        }
        for index in 0..<count {
            _ = encoder.encode(picture(index % 8, format), index: index + 1,
                               presentationTimeStamp: CMTime(value: Int64(index), timescale: 30), forceKeyFrame: keyFrameAt.contains(index))
        }
        encoder.invalidate()
        check(packets.count == count, "The encoder accepts the settings of the \(quality.rawValue) profile")
        return (1...count).map { packets[$0]! }
    }

    static func main() {
        // MARK: Messages
        let sets = [Data([0x67, 1, 2]), Data([0x68, 9])], sample = Data((0..<300).map { UInt8($0 & 255) })
        let whole = CameraPacket(data: CameraPacket(parameterSets: sets, sample: sample).encoded)
        check(whole?.parameterSets == sets && whole?.sample == sample, "A complete image survives the trip")
        let partial = CameraPacket(data: CameraPacket(parameterSets: nil, sample: sample).encoded)
        check(partial != nil && partial?.parameterSets == nil && partial?.sample == sample, "A dependent image survives the trip")
        let bytes = CameraPacket(parameterSets: sets, sample: Data([7])).encoded
        check((0..<bytes.count).allSatisfy { CameraPacket(data: bytes.prefix($0)) == nil }, "A truncated image is refused at every length")
        check(CameraPacket(data: Data([2]) + bytes.dropFirst()) == nil && CameraPacket(data: Data([1, 3]) + bytes.dropFirst(2)) == nil
              && CameraPacket(data: Data([1, 0]) + Data(count: CameraPacket.maximumSize)) == nil, "Another version, count or size is refused")
        check(CameraPacket(data: (Data([0, 0]) + bytes).dropFirst(2))?.parameterSets == sets, "Slices of a larger buffer are read correctly")
        var random = SystemRandomNumberGenerator()
        for _ in 0..<20_000 { _ = CameraPacket(data: Data((0..<Int.random(in: 0...40, using: &random)).map { _ in UInt8.random(in: 0...3, using: &random) })) }
        check(true, "Random bytes never crash the reader")
        check(CameraFormat(quality: .balanced).height == 1080 && CameraFormat(quality: .wifi).bitRate <= 2_000_000
              && CameraFormat(quality: .wifiMinimum).frameRate == 15, "Wi-Fi profiles use a smaller camera image")

        let tether = VirtualCameraModel.tetherCam, obs = VirtualCameraModel.obs
        check(VirtualCameraModel.preferred(among: ["x", obs.uid, tether.uid]) == tether, "With both cameras installed, the one every app accepts is used")
        check(VirtualCameraModel.preferred(among: ["x", obs.uid.lowercased()]) == obs && VirtualCameraModel.preferred(among: ["x"]) == nil,
              "OBS alone still serves, and other cameras are never touched")

        // MARK: The virtual camera
        let camera = FakeCamera()
        let timing = CameraReceiver.Timing(tick: 0.04, check: 0.15, blindCheck: 0.5, stall: 0.3, search: 0.2)
        var authorization = AVAuthorizationStatus.notDetermined, answer: ((Bool) -> Void)?, questions = 0
        let receiver = CameraReceiver(output: camera, timing: timing, authorization: { authorization },
                                      requestAccess: { questions += 1; answer = $0 })
        var statuses: [CameraStatus] = []
        receiver.onStatus = { statuses.append($0) }
        var receipts = 0
        func give(_ data: Data) { receiver.receive(data) { DispatchQueue.main.async { receipts += 1 } } }
        var wanted: Bool { statuses.last?.wanted == true }

        camera.set(readers: 1); wait(0.3)
        check(statuses.isEmpty && questions == 0 && camera.finds == 0, "While the companion offers nothing, nothing is watched or asked")
        camera.set(readers: 0)
        receiver.setOffered(true)
        until("The first offer asks for the permission of this Mac") { questions == 1 && statuses.last?.message.contains("macOS is asking") == true }
        receiver.recheck(); wait(0.5)
        check(questions == 1 && camera.finds == 0, "The question is not repeated while it is on screen, and nothing is used before the answer")
        authorization = .denied; answer?(false)
        until("A refusal is explained") { statuses.last?.message.contains("allow DeskLink in System Settings") == true && !wanted }
        authorization = .authorized
        camera.set(installed: false)
        until("A missing virtual camera is explained") { statuses.last?.message.contains("No virtual camera") == true }
        camera.set(installed: true)
        until("It is found by itself after being installed") { statuses.last?.message.contains("Ready. ") == true && !wanted }

        let packets = encode(.balanced, count: 60)
        check(packets.dropFirst().allSatisfy { CameraPacket(data: $0)!.parameterSets == nil }, "Only the first image is complete")
        give(packets[0]); until("An image nobody asked for is still confirmed") { receipts == 1 }
        check(!camera.isOpen && camera.shownCount == 0, "and never shown")

        // MARK: Use
        camera.set(readers: 1)
        until("Opening the camera asks for the companion's") { wanted }
        check(camera.opens == 0, "The virtual camera is not touched before the first image")
        for packet in packets.prefix(8) { give(packet); wait(0.02) }
        until("Every image is shown and confirmed") { camera.shownCount >= 8 && receipts == 9 }
        let first = camera.shown[0]
        check(CVPixelBufferGetWidth(first) == 1920 && CVPixelBufferGetHeight(first) == 1080, "Images have the size the camera announces")
        check((0..<8).allSatisfy { abs(brightness(camera.shown[$0], 0.05 + 0.1 * Double($0), 0.25) - 200) < 6
                                   && abs(brightness(camera.shown[$0], 0.95, 0.9) - 60) < 6 }, "Images arrive in order and keep their brightness")

        // Continuous use: the pauses must be short and away from the camera's own clock.
        camera.resetCounts()
        let start = Date(); var index = 8
        while Date().timeIntervalSince(start) < 3 { give(packets[index % 52 + 8]); index += 1; wait(0.033) }
        let pauses = camera.pauses
        print(String(format: "      %d pauses, start %.1f to %.1f ms after the clock, longest %.1f ms", pauses.count,
                     pauses.map(\.phase).min() ?? -1, pauses.map(\.phase).max() ?? -1, pauses.map(\.length).max() ?? -1))
        check(pauses.count >= 8 && wanted, "Use is checked regularly and does not interrupt an app which stays")
        check(pauses.allSatisfy { $0.phase >= 1 && $0.phase + $0.length < 15 }, "Every pause is at a moment nobody can see")
        camera.set(readers: 0, notify: false) // As the real one: nobody tells while this app feeds it.
        until("Closing the camera releases the companion's", seconds: 1) { !wanted }
        check(!camera.isOpen, "and the virtual camera")

        // MARK: Interruptions
        camera.set(readers: 1)
        until("A second use asks again") { wanted }
        let before = camera.shownCount
        give(packets[5]) // The end of the previous stream.
        until("An image which cannot be decoded asks for a complete one") { statuses.contains { $0.keyFrame == true && $0.wanted } }
        check(camera.shownCount == before, "and is not shown")
        for packet in packets.prefix(5) { give(packet) }
        until("A complete image continues the stream") { camera.shownCount >= before + 5 }
        statuses.removeAll { $0.keyFrame == true }
        wait(0.6)
        give(Data([9, 9, 9])); give(packets[0]); give(packets[1])
        until("Garbage is confirmed too and does not stop the stream") { camera.shownCount >= before + 7 && statuses.contains { $0.keyFrame == true } }
        statuses.removeAll { $0.keyFrame == true }
        wait(0.6)
        // For good, not only during one of the short pauses.
        check((0..<40).allSatisfy { _ in wait(0.01); return !camera.isOpen }, "When images stop, the camera returns to its own waiting image")
        check(wanted, "but the app still using it keeps the request")
        give(packets[0]); until("and the image returns by itself") { camera.isOpen }
        wait(0.35)
        camera.set(readers: 0)
        until("Closing it during an interruption is noticed") { !wanted && !camera.isOpen }

        // Two apps, one leaves.
        camera.set(readers: 2); until("Two apps") { wanted }
        for packet in packets.prefix(10) { give(packet); wait(0.03) }
        camera.set(readers: 1, notify: false)
        for packet in packets.dropFirst(10).prefix(20) { give(packet); wait(0.03) }
        check(wanted && camera.isOpen, "The camera stays on until the last app leaves")

        // MARK: Privacy
        receiver.setOffered(false); wait(0.1)
        check(!camera.isOpen && !wanted, "Withdrawing the offer closes everything at once")
        let after = camera.shownCount
        give(packets[0]); wait(0.2)
        check(camera.shownCount == after && !camera.isOpen, "Later images are never shown")
        statuses = []
        receiver.setOffered(true)
        until("A camera which was already open is noticed on return") { wanted }
        for packet in packets.prefix(30) { give(packet); wait(0.03) }
        check(wanted && camera.isOpen, "and keeps working without knowing its clock")
        camera.set(readers: 0, notify: false)
        for packet in packets.dropFirst(30).prefix(28) { give(packet); wait(0.03) }
        check(!wanted, "Its end is noticed too, with fewer checks")
        camera.set(readers: 1); until("Use before OBS opens") { wanted }
        give(packets[0]); until("Shown before OBS opens") { camera.isOpen }
        camera.set(taken: true)
        until("OBS itself has priority over DeskLink", seconds: 1) { !wanted && !camera.isOpen && statuses.last?.message.contains("OBS is open") == true }
        camera.set(taken: false)
        until("The camera returns after OBS closes", seconds: 1) { wanted }
        camera.refuses = true
        give(packets[0]); until("A refusal of the virtual camera is explained") { statuses.last?.message.contains("didn't accept") == true }
        camera.refuses = false
        give(packets[1]); until("and is tried again") { camera.isOpen }
        receiver.stop(); wait(0.1)
        check(!camera.isOpen, "The end of the session closes the virtual camera")

        // MARK: A camera which only takes images during the use
        camera.set(readers: 0); camera.name = tether.name; camera.takesOnlyWhileInUse = true
        receiver.setOffered(true)
        until("The message names the camera to choose") { statuses.last?.message.contains("“TetherCam”") == true && !wanted }
        camera.set(readers: 1); until("It is noticed in the same way") { wanted }
        camera.resetCounts(); index = 0
        func feed(_ seconds: Double, while condition: () -> Bool = { true }) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end, condition() { give(packets[index % 60]); index += 1; wait(0.033) }
        }
        feed(2)
        check(wanted && camera.opens == 1 && camera.pauses.isEmpty && camera.shownCount > 40, "While it takes the images, there is never a pause")
        for turn in 1...3 {
            camera.set(readers: 0, notify: false); feed(1.2, while: { camera.refused < 3 * turn })
            camera.set(readers: 1, notify: false); feed(0.3)
        }
        check(camera.refused >= 9 && wanted && camera.opens == 1 && camera.pauses.isEmpty, "Apps which open it soon after another left see no pause either (\(camera.refused) refusals)")
        camera.stuck = true; feed(1.2); camera.stuck = false
        check(wanted && camera.opens > 1, "An app which stops for a moment is not mistaken for one which left")
        feed(0.2)
        let last = camera.shownCount
        camera.set(readers: 0, notify: false); feed(2, while: { wanted })
        check(!wanted && !camera.isOpen, "Refused images release the companion's camera")
        check(camera.shownCount - last <= 11, "after about ten images nobody saw (\(camera.shownCount - last))")
        camera.set(readers: 1); until("The next use begins as the first") { wanted }
        give(packets[0]); until("and shows images again") { camera.isOpen }
        receiver.stop(); wait(0.1)
        check(!camera.isOpen, "The end of the session closes this one too")
        camera.takesOnlyWhileInUse = false; camera.name = obs.name

        // MARK: Smaller images and flood
        receiver.setOffered(true); until("A session over Wi-Fi") { wanted }
        camera.resetCounts()
        for packet in encode(.wifi, count: 5) { give(packet); wait(0.02) }
        until("Smaller images are enlarged") { camera.shownCount >= 5 }
        check(camera.shown.allSatisfy { CVPixelBufferGetWidth($0) == 1920 && CVPixelBufferGetHeight($0) == 1080 }
              && abs(brightness(camera.shown[4], 0.45, 0.25) - 200) < 6, "to the announced size, with the same content")
        let confirmed = receipts
        for _ in 0..<400 { give(packets[0]) }
        until("A flood is confirmed without forming a queue", seconds: 5) { receipts == confirmed + 400 }
        check(camera.shownCount < 200, "and mostly discarded (\(camera.shownCount) shown)")
        receiver.stop(); wait(0.1)
        var rhythm = CameraRhythm()
        for time in [10.0, 10.033, 10.066, 10.366, 10.4] { rhythm.record(time) }
        check(rhythm.stalls == 1 && abs(rhythm.longest - 0.3) < 0.001, "A stall between images is measured for the log")
        print("PASS: \(checks) camera checks; no camera was opened and no permission requested")
        exit(0)
    }
}
