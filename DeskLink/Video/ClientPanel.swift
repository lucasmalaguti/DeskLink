import AppKit
import CoreGraphics

/// One mode of the companion's panel, without CoreGraphics so that the choice can be tested.
struct PanelMode: Equatable {
    let id: Int32
    let width: Int
    let height: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double
    let isNative: Bool
    var isUsable = true

    /// macOS draws a scaled mode in its own size and then stretches it over the panel,
    /// which blurs an image that is already complete. This is the mode with the same
    /// shape and rate in which one pixel of the image is one pixel of the panel.
    func sharpest(among modes: [PanelMode]) -> PanelMode? {
        guard pixelWidth > 0, pixelHeight > 0,
              let native = modes.filter(\.isNative).map(\.pixelWidth).max(), pixelWidth < native else { return nil }
        let shape = Double(pixelWidth) / Double(pixelHeight)
        return modes.filter {
            $0.isUsable && $0.pixelWidth == native && $0.pixelHeight > 0
                && $0.pixelWidth % 2 == 0 && $0.pixelHeight % 2 == 0
                && abs(Double($0.pixelWidth) / Double($0.pixelHeight) / shape - 1) < 0.01
                && abs($0.refreshRate - refreshRate) < 0.5
        }.max { $0.width < $1.width } // A larger desktop never pushes the companion's own windows around.
    }
}

protocol PanelHardware {
    var builtInDisplay: CGDirectDisplayID? { get }
    func currentMode(of display: CGDirectDisplayID) -> PanelMode?
    func modes(of display: CGDirectDisplayID) -> [PanelMode]
    func apply(_ mode: PanelMode, to display: CGDirectDisplayID) -> Bool
}

struct BuiltInPanelHardware: PanelHardware {
    var builtInDisplay: CGDirectDisplayID? {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return nil }
        return displays.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }

    func currentMode(of display: CGDirectDisplayID) -> PanelMode? {
        CGDisplayCopyDisplayMode(display).map(Self.describe)
    }

    func modes(of display: CGDirectDisplayID) -> [PanelMode] { all(display).map(Self.describe) }

    /// `.forAppOnly`: macOS itself restores the user's mode if DeskLink quits or crashes.
    func apply(_ mode: PanelMode, to display: CGDirectDisplayID) -> Bool {
        guard let target = all(display).first(where: { Self.describe($0) == mode }) else { return false }
        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success, let configuration else { return false }
        guard CGConfigureDisplayWithDisplayMode(configuration, display, target, nil) == .success else {
            CGCancelDisplayConfiguration(configuration)
            return false
        }
        return CGCompleteDisplayConfiguration(configuration, .forAppOnly) == .success
    }

    private func all(_ display: CGDirectDisplayID) -> [CGDisplayMode] {
        CGDisplayCopyAllDisplayModes(display, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary)
            as? [CGDisplayMode] ?? []
    }

    private static func describe(_ mode: CGDisplayMode) -> PanelMode {
        PanelMode(id: mode.ioDisplayModeID, width: mode.width, height: mode.height,
                  pixelWidth: mode.pixelWidth, pixelHeight: mode.pixelHeight, refreshRate: mode.refreshRate,
                  isNative: mode.ioFlags & UInt32(kDisplayModeNativeFlag) != 0,
                  isUsable: mode.isUsableForDesktopGUI())
    }
}

/// Uses every pixel of the companion's panel while a sharp image is on it, and gives
/// the user's own resolution back as soon as it is not. Main thread only.
final class ClientPanel {
    static var shared = ClientPanel() // Replaced only by tests.

    private let hardware: PanelHardware
    private var changed: (display: CGDirectDisplayID, original: PanelMode, sharp: PanelMode)?
    private var refused: PanelMode?

    init(hardware: PanelHardware = BuiltInPanelHardware()) { self.hardware = hardware }

    var isSharp: Bool { changed != nil }

    /// The resolution chosen by the user, even while another one is temporarily in use.
    func userMode(of display: CGDirectDisplayID) -> PanelMode? {
        if let changed, changed.display == display { return changed.original }
        return hardware.currentMode(of: display)
    }

    /// Nil when the panel already shows every pixel, or is not the companion's own.
    func sharpMode(of display: CGDirectDisplayID) -> PanelMode? {
        guard hardware.builtInDisplay == display else { return nil }
        return userMode(of: display)?.sharpest(among: hardware.modes(of: display))
    }

    /// Only an image made for the panel changes its mode: with any other one the
    /// change would blink the screen and improve nothing.
    func show(imageWidth: Int, imageHeight: Int) {
        if let changed, changed.sharp.pixelWidth == imageWidth, changed.sharp.pixelHeight == imageHeight { return }
        giveBack()
        guard changed == nil, let display = hardware.builtInDisplay, let original = hardware.currentMode(of: display),
              let sharp = original.sharpest(among: hardware.modes(of: display)),
              sharp.pixelWidth == imageWidth, sharp.pixelHeight == imageHeight, refused != sharp else { return }
        guard hardware.apply(sharp, to: display) else {
            refused = sharp // Do not blink the screen again on every retry.
            DeskLinkLogger.shared.warning("macOS refused the display's native resolution; the image continues, less sharp.")
            return
        }
        changed = (display, original, sharp)
        DeskLinkLogger.shared.info("Display set to \(sharp.pixelWidth) × \(sharp.pixelHeight) during the session; the user's resolution is \(original.width) × \(original.height).")
    }

    func restore() {
        refused = nil
        giveBack()
    }

    private func giveBack() {
        guard let changed else { return }
        // Someone else chose another resolution meanwhile: that choice stands.
        if let current = hardware.currentMode(of: changed.display), current != changed.sharp {
            self.changed = nil
            return
        }
        guard hardware.apply(changed.original, to: changed.display) else {
            DeskLinkLogger.shared.warning("macOS has not restored the display's resolution yet; it returns when DeskLink quits.")
            return
        }
        self.changed = nil
        DeskLinkLogger.shared.info("Display resolution restored: \(changed.original.width) × \(changed.original.height).")
    }
}

extension DisplayRequest {
    static func currentCompanionDisplay(quality: VideoQualityProfile, sharp: Bool = false,
                                      panel: ClientPanel = .shared) -> DisplayRequest {
        let screen = preferredClientScreen()
        let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")
        let displayID = (screen?.deviceDescription[screenNumberKey] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
            ?? CGMainDisplayID()
        // AppKit describes the mode in use, which may be DeskLink's own and lags behind changes.
        let mode = panel.userMode(of: displayID)
        let fallbackWidth = Int((screen?.frame.width ?? 1280) * (screen?.backingScaleFactor ?? 2))
        let fallbackHeight = Int((screen?.frame.height ?? 800) * (screen?.backingScaleFactor ?? 2))
        let sharpMode = sharp ? panel.sharpMode(of: displayID) : nil

        return DisplayRequest(
            pixelWidth: max(mode?.pixelWidth ?? fallbackWidth, 640),
            pixelHeight: max(mode?.pixelHeight ?? fallbackHeight, 480),
            refreshRate: preferredRefreshRate(modeRate: mode?.refreshRate ?? 0,
                maximumFPS: screen?.maximumFramesPerSecond ?? 0,
                minimumInterval: screen?.minimumRefreshInterval ?? 0,
                maximumInterval: screen?.maximumRefreshInterval ?? 0),
            quality: quality,
            sharpWidth: sharpMode?.pixelWidth,
            sharpHeight: sharpMode?.pixelHeight,
            sharpHalves: sharpMode == nil ? nil : true
        )
    }
}
