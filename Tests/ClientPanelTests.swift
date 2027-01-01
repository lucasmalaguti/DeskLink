import CoreGraphics
import Foundation

func runClientPanelTests() {
    let modes = FakePanel().all
    check(FakePanel.user.sharpest(among: modes) == FakePanel.native1x,
          "The panel's own pixels are chosen, with the largest desktop so that local windows stay in place")
    check(FakePanel.userBelowNotch.sharpest(among: modes) == FakePanel.belowNotch, "A desktop below the camera keeps its shape")
    check(FakePanel.native1x.sharpest(among: modes) == nil && FakePanel.native2x.sharpest(among: modes) == nil
          && FakePanel.more.sharpest(among: modes) == nil, "A mode which already covers every pixel is left alone")
    check(FakePanel.user.sharpest(among: [FakePanel.native60, FakePanel.user]) == nil, "The refresh rate is never traded for sharpness")
    var unusable = FakePanel.native1x; unusable.isUsable = false
    check(FakePanel.user.sharpest(among: [unusable, FakePanel.native2x]) == FakePanel.native2x, "A mode macOS does not offer is skipped")
    check(FakePanel.user.sharpest(among: [FakePanel.user, FakePanel.belowNotch]) == nil, "Without a known native size nothing is guessed")

    let hardware = FakePanel(), panel = ClientPanel(hardware: hardware), display = FakePanel.display
    let ordinary = DisplayRequest.currentCompanionDisplay(quality: .quality, sharp: false, panel: panel)
    let sharp = DisplayRequest.currentCompanionDisplay(quality: .quality, sharp: true, panel: panel)
    check(ordinary.pixelWidth == 2048 && ordinary.pixelHeight == 1330 && !ordinary.isSharp && ordinary.sharpWidth == nil,
          "The ordinary request is unchanged")
    check(sharp.isSharp && sharp.pixelWidth == 2048 && sharp.pixelHeight == 1330 && sharp.videoWidth == 3024 && sharp.videoHeight == 1964,
          "A sharp request keeps the desktop's size and asks for the panel's pixels")
    check(sharp.isSplit && ordinary.sharpHalves == nil, "Only a sharp request says that this companion joins two halves")
    panel.show(imageWidth: 2048, imageHeight: 1330)
    check(hardware.applied.isEmpty && !panel.isSharp, "An ordinary image never changes the companion's resolution")
    panel.show(imageWidth: 3024, imageHeight: 1964)
    panel.show(imageWidth: 3024, imageHeight: 1964)
    check(hardware.applied == [1] && panel.isSharp, "A sharp image changes it once, not at every repetition")
    check(panel.userMode(of: display) == FakePanel.user
          && DisplayRequest.currentCompanionDisplay(quality: .quality, sharp: true, panel: panel).pixelWidth == 2048,
          "Reconnecting meanwhile still asks for the user's desktop, not the temporary one")
    panel.restore(); panel.restore()
    check(hardware.applied == [1, 5] && hardware.current == FakePanel.user && !panel.isSharp, "The user's resolution returns exactly once")
    panel.show(imageWidth: 3024, imageHeight: 1964)
    panel.show(imageWidth: 2048, imageHeight: 1330)
    check(hardware.current == FakePanel.user && !panel.isSharp, "A main Mac which falls back to the ordinary image also returns the resolution")
    panel.show(imageWidth: 3024, imageHeight: 1964)
    hardware.current = FakePanel.more
    hardware.applied = []
    panel.restore()
    check(hardware.applied.isEmpty && hardware.current == FakePanel.more && !panel.isSharp, "A resolution chosen meanwhile by the user stands")

    hardware.current = FakePanel.user
    hardware.refuses = true
    for _ in 0..<5 { panel.show(imageWidth: 3024, imageHeight: 1964) }
    check(hardware.applied == [1] && !panel.isSharp, "A refusal is not repeated while the same image is shown")
    panel.restore(); hardware.refuses = false
    panel.show(imageWidth: 3024, imageHeight: 1964)
    check(panel.isSharp, "The next session may try again")
    hardware.refuses = true; panel.restore()
    check(panel.isSharp && panel.userMode(of: display) == FakePanel.user, "The user's resolution is not forgotten while macOS cannot return it")
    hardware.refuses = false; panel.restore()
    check(hardware.current == FakePanel.user && !panel.isSharp, "It is returned at the next opportunity")
    hardware.builtInDisplay = nil
    hardware.applied = []
    panel.show(imageWidth: 3024, imageHeight: 1964)
    check(hardware.applied.isEmpty && !DisplayRequest.currentCompanionDisplay(quality: .quality, sharp: true, panel: panel).isSharp,
          "External displays are never changed")
}
