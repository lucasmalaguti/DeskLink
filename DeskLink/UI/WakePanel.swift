import AppKit
import SwiftUI

/// Progress of waking the main Mac without a session. In menu-only mode the full
/// settings window would flash over the companion for a few seconds and vanish.
/// This notice never activates DeskLink nor takes the keyboard from another app.
final class WakePanel {
    static let title = "Waking the Main Mac"
    private var panel: NSPanel?
    var isVisible: Bool { panel?.isVisible == true }

    func show(onCancel: @escaping () -> Void) {
        let content = FirstClickHostingView(rootView: WakeNotice(onCancel: onCancel))
        let panel = self.panel ?? {
            let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.title = Self.title
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.level = .floating
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            self.panel = panel
            return panel
        }()
        panel.contentView = content
        panel.setContentSize(content.fittingSize)
        panel.center()
        panel.orderFrontRegardless()
    }

    func hide() { panel?.orderOut(nil) }
}

/// The panel is never the key window: without this, the first click is only absorbed.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct WakeNotice: View {
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text("Waking the main Mac…").font(.headline)
                Text("Its image appears here in a few seconds.").font(.caption).foregroundStyle(.secondary)
            }
            Button("Cancel", action: onCancel).padding(.leading, 10)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .fixedSize()
    }
}
