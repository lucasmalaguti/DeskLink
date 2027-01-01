import CoreGraphics
import Foundation

struct VirtualDisplayArrangementStore {
    private enum Key {
        static let originX = "VirtualDisplayArrangement.v1.originX"
        static let originY = "VirtualDisplayArrangement.v1.originY"
        static let hasSavedOrigin = "VirtualDisplayArrangement.v1.hasSavedOrigin"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> CGPoint? {
        guard defaults.bool(forKey: Key.hasSavedOrigin) else {
            return nil
        }
        return CGPoint(
            x: defaults.double(forKey: Key.originX),
            y: defaults.double(forKey: Key.originY)
        )
    }

    @discardableResult
    func save(_ origin: CGPoint) -> Bool {
        if load() == origin {
            return false
        }
        defaults.set(Double(origin.x), forKey: Key.originX)
        defaults.set(Double(origin.y), forKey: Key.originY)
        defaults.set(true, forKey: Key.hasSavedOrigin)
        return true
    }
}

enum VirtualDisplayError: LocalizedError {
    case invalidResolution
    case requestedModeUnavailable
    case modeSelectionFailed(CGError)
    case arrangementFailed(CGError)

    var errorDescription: String? {
        switch self {
        case .invalidResolution:
            return "The companion Mac sent an invalid resolution."
        case .requestedModeUnavailable:
            return "The virtual display was created, but the requested resolution didn't appear."
        case .modeSelectionFailed(let error):
            return "The virtual display's resolution couldn't be selected (\(error.rawValue))."
        case .arrangementFailed(let error):
            return "The virtual display couldn't be positioned (\(error.rawValue))."
        }
    }
}

private extension DisplayRequest {
    func matches(_ mode: CGDisplayMode) -> Bool {
        matchesMode(width: mode.width, height: mode.height, pixelWidth: mode.pixelWidth,
                    pixelHeight: mode.pixelHeight, refreshRate: mode.refreshRate)
    }
}

final class VirtualDisplayManager {
    private let arrangementStore: VirtualDisplayArrangementStore
    private let stateLock = NSLock()
    private var handle: DSKVirtualDisplayHandle?
    private var configuredDisplayID: CGDirectDisplayID?
    private var registeredForDisplayChanges = false
    private var creationGeneration = UUID()
    private var pendingModeCheck: DispatchWorkItem?

    init(userDefaults: UserDefaults = .standard) {
        arrangementStore = VirtualDisplayArrangementStore(defaults: userDefaults)
        let result = CGDisplayRegisterReconfigurationCallback(
            Self.displayReconfigurationCallback,
            Unmanaged.passUnretained(self).toOpaque()
        )
        registeredForDisplayChanges = result == .success
        if result != .success {
            DeskLinkLogger.shared.warning(
                "Changes in the display arrangement can't be observed (\(result.rawValue)); the position is still saved when the session ends."
            )
        }
    }

    deinit {
        if registeredForDisplayChanges {
            CGDisplayRemoveReconfigurationCallback(
                Self.displayReconfigurationCallback,
                Unmanaged.passUnretained(self).toOpaque()
            )
        }
    }

    var displayID: CGDirectDisplayID? {
        guard let handle, handle.isValid else { return nil }
        return handle.displayID
    }

    /// The WindowServer publishes modes through AppKit's event loop. Querying in
    /// the same main-queue turn as applySettings can return an empty mode list.
    func create(for request: DisplayRequest, completion: @escaping (Result<CGDirectDisplayID, Error>) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        destroy()
        guard (640...8_192).contains(request.pixelWidth),
              (480...8_192).contains(request.pixelHeight),
              request.refreshRate.isFinite, (1...120).contains(request.refreshRate) else {
            completion(.failure(VirtualDisplayError.invalidResolution))
            return
        }

        do {
            let handle = try DSKVirtualDisplayHandle(
                pixelWidth: UInt32(request.pixelWidth),
                pixelHeight: UInt32(request.pixelHeight),
                refreshRate: request.refreshRate,
                highDensity: request.isSharp,
                name: "DeskLink Display"
            )
            self.handle = handle
            let generation = creationGeneration
            let deadline = ProcessInfo.processInfo.systemUptime + 4
            DeskLinkLogger.shared.info("Virtual display ID \(handle.displayID) created; waiting for mode \(request.summary).")
            scheduleModeCheck(for: request, generation: generation, deadline: deadline, completion: completion)
        } catch {
            destroy()
            completion(.failure(error))
        }
    }

    private func scheduleModeCheck(for request: DisplayRequest, generation: UUID, deadline: TimeInterval,
                                   completion: @escaping (Result<CGDirectDisplayID, Error>) -> Void) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.creationGeneration == generation else { return }
            self.checkMode(for: request, generation: generation, deadline: deadline, completion: completion)
        }
        pendingModeCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    private func checkMode(for request: DisplayRequest, generation: UUID, deadline: TimeInterval,
                           completion: @escaping (Result<CGDirectDisplayID, Error>) -> Void) {
        guard generation == creationGeneration, let handle, handle.isValid else { return }
        let displayID = handle.displayID
        // The plain list hides a high-density mode behind the ordinary one of the same size.
        let options = request.isSharp ? [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary : nil
        let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] ?? []
        guard let requestedMode = modes.first(where: request.matches) else {
            if ProcessInfo.processInfo.systemUptime < deadline {
                scheduleModeCheck(for: request, generation: generation, deadline: deadline, completion: completion)
                return
            }
            let available = modes
                .map { "\($0.width)×\($0.height) (\($0.pixelWidth)×\($0.pixelHeight)) @ \($0.refreshRate) Hz" }
                .joined(separator: ", ")
            DeskLinkLogger.shared.error(
                "Timed out waiting for virtual mode \(request.summary), ID \(displayID). Modes found: \(available.isEmpty ? "none" : available)."
            )
            destroy()
            completion(.failure(VirtualDisplayError.requestedModeUnavailable))
            return
        }

        let modeResult = CGDisplaySetDisplayMode(displayID, requestedMode, nil)
        guard modeResult == .success else {
            destroy()
            completion(.failure(VirtualDisplayError.modeSelectionFailed(modeResult)))
            return
        }
        guard let appliedMode = CGDisplayCopyDisplayMode(displayID),
              request.matches(appliedMode) else {
            DeskLinkLogger.shared.error("macOS did not keep the requested virtual mode: \(request.summary).")
            destroy()
            completion(.failure(VirtualDisplayError.requestedModeUnavailable))
            return
        }

        let origin = savedOrigin() ?? defaultRightOrigin(for: displayID)
        do {
            try arrange(displayID, at: origin)
        } catch {
            destroy()
            completion(.failure(error))
            return
        }
        setConfiguredDisplayID(displayID)
        let appliedOrigin = CGDisplayBounds(displayID).origin
        DeskLinkLogger.shared.info(
            "Virtual display created: ID \(displayID), \(request.summary), \(appliedMode.pixelWidth) × \(appliedMode.pixelHeight) pixels, confirmed rate \(appliedMode.refreshRate) Hz, origin \(formatted(appliedOrigin))."
        )
        pendingModeCheck = nil
        completion(.success(displayID))
    }

    func destroy() {
        dispatchPrecondition(condition: .onQueue(.main))
        creationGeneration = UUID()
        pendingModeCheck?.cancel()
        pendingModeCheck = nil
        if let displayID, isConfigured(displayID) {
            saveCurrentOrigin(for: displayID)
            DeskLinkLogger.shared.info("Removing virtual display ID \(displayID).")
        }
        setConfiguredDisplayID(nil)
        handle?.invalidate()
        handle = nil
    }

    private func defaultRightOrigin(for virtualDisplayID: CGDirectDisplayID) -> CGPoint {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else {
            return .zero
        }
        var displays = Array(repeating: CGDirectDisplayID(), count: Int(count))
        guard CGGetOnlineDisplayList(count, &displays, &count) == .success else {
            return .zero
        }

        let existing = displays
            .prefix(Int(count))
            .filter { $0 != virtualDisplayID }
            .map(CGDisplayBounds)
        let rightEdge = existing.map(\.maxX).max() ?? 0
        let topEdge = existing.map(\.minY).min() ?? 0
        return CGPoint(x: rightEdge, y: topEdge)
    }

    private func arrange(
        _ virtualDisplayID: CGDirectDisplayID,
        at origin: CGPoint
    ) throws {
        var configuration: CGDisplayConfigRef?
        let beginResult = CGBeginDisplayConfiguration(&configuration)
        guard beginResult == .success, let configuration else {
            throw VirtualDisplayError.arrangementFailed(beginResult)
        }

        let originResult = CGConfigureDisplayOrigin(
            configuration,
            virtualDisplayID,
            Int32(clamping: Int(origin.x.rounded())),
            Int32(clamping: Int(origin.y.rounded()))
        )
        guard originResult == .success else {
            CGCancelDisplayConfiguration(configuration)
            throw VirtualDisplayError.arrangementFailed(originResult)
        }

        let completeResult = CGCompleteDisplayConfiguration(configuration, .forSession)
        guard completeResult == .success else {
            throw VirtualDisplayError.arrangementFailed(completeResult)
        }
    }

    private func savedOrigin() -> CGPoint? {
        guard let origin = arrangementStore.load() else { return nil }
        DeskLinkLogger.shared.info(
            "Restoring the saved arrangement of the virtual display: origin \(formatted(origin))."
        )
        return origin
    }

    private func saveCurrentOrigin(for displayID: CGDirectDisplayID) {
        guard isConfigured(displayID), CGDisplayIsOnline(displayID) != 0 else {
            return
        }

        let origin = CGDisplayBounds(displayID).origin
        guard arrangementStore.save(origin) else { return }
        DeskLinkLogger.shared.info(
            "Virtual display arrangement saved: origin \(formatted(origin))."
        )
    }

    private func formatted(_ origin: CGPoint) -> String {
        "(\(Int(origin.x.rounded())), \(Int(origin.y.rounded())))"
    }

    private func isConfigured(_ displayID: CGDirectDisplayID) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return configuredDisplayID == displayID
    }

    private func setConfiguredDisplayID(_ displayID: CGDirectDisplayID?) {
        stateLock.lock()
        configuredDisplayID = displayID
        stateLock.unlock()
    }

    private static let displayReconfigurationCallback:
        CGDisplayReconfigurationCallBack = { displayID, flags, userInfo in
            guard let userInfo,
                  !flags.contains(.beginConfigurationFlag),
                  flags.contains(.movedFlag) || flags.contains(.desktopShapeChangedFlag) else {
                return
            }

            let manager = Unmanaged<VirtualDisplayManager>
                .fromOpaque(userInfo)
                .takeUnretainedValue()
            manager.saveCurrentOrigin(for: displayID)
        }
}
