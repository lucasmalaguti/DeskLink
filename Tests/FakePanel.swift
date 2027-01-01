import AppKit
import Foundation

/// The modes reported by a 14-inch MacBook Pro. Nothing here changes a real display.
final class FakePanel: PanelHardware {
    static let native1x = PanelMode(id: 1, width: 3024, height: 1964, pixelWidth: 3024, pixelHeight: 1964, refreshRate: 120, isNative: true)
    static let native2x = PanelMode(id: 2, width: 1512, height: 982, pixelWidth: 3024, pixelHeight: 1964, refreshRate: 120, isNative: true)
    static let native60 = PanelMode(id: 3, width: 3024, height: 1964, pixelWidth: 3024, pixelHeight: 1964, refreshRate: 60, isNative: true)
    static let belowNotch = PanelMode(id: 4, width: 3024, height: 1890, pixelWidth: 3024, pixelHeight: 1890, refreshRate: 120, isNative: false)
    static let user = PanelMode(id: 5, width: 2048, height: 1330, pixelWidth: 2048, pixelHeight: 1330, refreshRate: 120, isNative: false)
    static let userBelowNotch = PanelMode(id: 6, width: 2048, height: 1280, pixelWidth: 2048, pixelHeight: 1280, refreshRate: 120, isNative: false)
    static let more = PanelMode(id: 7, width: 1800, height: 1169, pixelWidth: 3600, pixelHeight: 2338, refreshRate: 120, isNative: false)

    /// The screen which would show the session, whichever this Mac is using now.
    static let display = (DisplayRequest.preferredClientScreen()?
        .deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
    var builtInDisplay: CGDirectDisplayID? = display
    var current: PanelMode? = user
    var all = [native2x, native60, native1x, belowNotch, user, userBelowNotch, more]
    var applied: [Int32] = []
    var refuses = false
    func currentMode(of display: CGDirectDisplayID) -> PanelMode? { current }
    func modes(of display: CGDirectDisplayID) -> [PanelMode] { all }
    func apply(_ mode: PanelMode, to display: CGDirectDisplayID) -> Bool {
        applied.append(mode.id)
        guard !refuses else { return false }
        current = mode
        return true
    }
}
