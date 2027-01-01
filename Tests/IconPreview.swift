import AppKit

@main
struct IconPreview {
    static func main() throws {
        let image = NSImage(size: NSSize(width: 540, height: 180))
        image.lockFocus()
        NSColor(calibratedWhite: 0.93, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: 270, height: 180).fill()
        NSColor.white.setFill()
        NSRect(x: 270, y: 0, width: 270, height: 180).fill()
        let icon = DeskLinkMenuIcon.image
        icon.draw(in: NSRect(x: 54, y: 36, width: 162, height: 108))
        icon.draw(in: NSRect(x: 324, y: 36, width: 162, height: 108))
        NSColor.white.setFill()
        NSRect(x: 270, y: 0, width: 270, height: 180).fill(using: .difference)
        image.unlockFocus()
        let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
        try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
    }
}
