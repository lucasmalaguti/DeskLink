import AppKit
import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation

/// A camera other apps of this Mac can choose, which shows the images it is given.
/// Used from a single queue.
protocol VirtualCamera: AnyObject {
    /// As other apps list it.
    var name: String { get }
    /// It only takes images while an app uses it, so a full queue tells that nobody does.
    /// The other kind takes them anyway.
    var takesOnlyWhileInUse: Bool { get }
    /// Called on the queue given to `find`, with the host time of the change.
    var onUseChange: ((UInt64) -> Void)? { get set }
    /// Whether its own app is open and may be using it.
    var isTaken: Bool { get }
    /// Looks for the device again if necessary.
    func find(on queue: DispatchQueue) -> Bool
    func forget()
    /// Whether anyone uses the camera, which includes this app between `open` and `close`.
    var isInUse: Bool { get }
    func open() -> Bool
    func close()
    func show(_ image: CVPixelBuffer) -> Bool
}

struct VirtualCameraModel: Equatable {
    let name: String
    let uid: String // The same in every installation.
    /// The app which may be using the camera whenever it is open.
    let owner: String?
    let takesOnlyWhileInUse: Bool

    /// Publishes 4:2:0 video range, the only kind apps made for iPad and iPhone accept, such
    /// as WhatsApp. Its own app only uses the camera while an iPhone sends it images.
    static let tetherCam = VirtualCameraModel(name: "TetherCam", uid: "7E1A0B62-5C0D-4E2B-9F5B-2C1D4A8E7C01",
                                              owner: nil, takesOnlyWhileInUse: true)
    static let obs = VirtualCameraModel(name: "OBS Virtual Camera", uid: "7626645E-4425-469E-9D8B-97E0FA59AC75",
                                        owner: "com.obsproject.obs-studio", takesOnlyWhileInUse: false)

    static let known = [tetherCam, obs] // Only one is used, the first one installed.

    static func preferred(among uids: [String], of models: [VirtualCameraModel] = known) -> VirtualCameraModel? {
        models.first { model in uids.contains { $0.caseInsensitiveCompare(model.uid) == .orderedSame } }
    }
}

/// A camera installed by another app, which publishes its input for any app allowed to use
/// cameras. That app does not need to be open. Nothing is loaded into this process.
final class InstalledVirtualCamera: VirtualCamera {
    private let models: [VirtualCameraModel]
    private var model: VirtualCameraModel
    var name: String { model.name }
    var takesOnlyWhileInUse: Bool { model.takesOnlyWhileInUse }

    var onUseChange: ((UInt64) -> Void)?
    private var device = CMIOObjectID(kCMIOObjectUnknown)
    private var input = CMIOStreamID(kCMIOObjectUnknown)
    private var listener: (queue: DispatchQueue, block: CMIOObjectPropertyListenerBlock)?
    private var images: CMSimpleQueue?
    private var format: CMVideoFormatDescription?

    init(models: [VirtualCameraModel] = VirtualCameraModel.known) {
        self.models = models
        model = models[0]
    }

    deinit { forget() }

    var isTaken: Bool {
        model.owner.map { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty } ?? false
    }

    func find(on queue: DispatchQueue) -> Bool {
        if device != kCMIOObjectUnknown, let usage, usage != 0 { return true } // Never change it during the use.
        let devices = Self.objects(CMIOObjectID(kCMIOObjectSystemObject), kCMIOHardwarePropertyDevices).map { ($0, Self.uid(of: $0)) }
        guard let best = VirtualCameraModel.preferred(among: devices.map(\.1), of: models),
              let found = devices.first(where: { $0.1.caseInsensitiveCompare(best.uid) == .orderedSame })?.0 else {
            forget()
            return false
        }
        if found == device { return true }
        forget() // Another one was installed, or this one was updated or removed.
        let streams = Self.objects(found, kCMIODevicePropertyStreams)
        guard streams.count == 2 else { return false } // What apps see, then what they are given.
        model = best
        device = found
        input = streams[1]
        let block: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.onUseChange?(DispatchTime.now().uptimeNanoseconds)
        }
        var address = Self.address(kCMIODevicePropertyDeviceIsRunningSomewhere)
        if CMIOObjectAddPropertyListenerBlock(found, &address, queue, block) == noErr { listener = (queue, block) }
        return true
    }

    func forget() {
        close()
        if let listener {
            var address = Self.address(kCMIODevicePropertyDeviceIsRunningSomewhere)
            CMIOObjectRemovePropertyListenerBlock(device, &address, listener.queue, listener.block)
        }
        listener = nil
        device = CMIOObjectID(kCMIOObjectUnknown)
    }

    var isInUse: Bool { usage ?? 0 != 0 }
    private var usage: UInt32? { Self.value(device, kCMIODevicePropertyDeviceIsRunningSomewhere, UInt32(0)) }

    func open() -> Bool {
        guard images == nil else { return true }
        var result: Unmanaged<CMSimpleQueue>?
        guard CMIOStreamCopyBufferQueue(input, { _, _, _ in }, nil, &result) == noErr,
              let queue = result?.takeRetainedValue() else { return false }
        guard CMIODeviceStartStream(device, input) == noErr else { return false }
        images = queue
        return true
    }

    func close() {
        guard images != nil else { return }
        CMIODeviceStopStream(device, input)
        images = nil
    }

    func show(_ image: CVPixelBuffer) -> Bool {
        guard let images, CMSimpleQueueGetCount(images) < CMSimpleQueueGetCapacity(images) else { return false }
        if format.map({ CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: image) }) != true {
            format = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: image,
                                                         formatDescriptionOut: &format)
        }
        guard let format else { return false }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return false }
        // The queue takes one reference; the camera releases it.
        let reference = Unmanaged.passRetained(sample)
        guard CMSimpleQueueEnqueue(images, element: reference.toOpaque()) == noErr else {
            reference.release()
            return false
        }
        return true
    }

    private static func address(_ selector: Int) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(selector),
                                  mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                  mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }

    private static func value<T>(_ object: CMIOObjectID, _ selector: Int, _ initial: T) -> T? {
        var address = address(selector), value = initial, used: UInt32 = 0
        let status = withUnsafeMutablePointer(to: &value) {
            CMIOObjectGetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<T>.size), &used, $0)
        }
        return status == noErr ? value : nil
    }

    private static func uid(of device: CMIOObjectID) -> String {
        value(device, kCMIODevicePropertyDeviceUID, Unmanaged<CFString>?.none)??.takeRetainedValue() as String? ?? ""
    }

    private static func objects(_ owner: CMIOObjectID, _ selector: Int) -> [CMIOObjectID] {
        var address = address(selector), size: UInt32 = 0, used: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(owner, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var result = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        guard CMIOObjectGetPropertyData(owner, &address, 0, nil, size, &used, &result) == noErr else { return [] }
        return Array(result.prefix(Int(used) / MemoryLayout<CMIOObjectID>.size))
    }
}
