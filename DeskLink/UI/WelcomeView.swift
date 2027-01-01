import SwiftUI

/// The first question on a new installation. Everything else depends on it.
struct WelcomeView: View {
    let choose: (MacRole) -> Void

    var body: some View {
        VStack(spacing: 20) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().frame(width: 84, height: 84)
                .scaleEffect(1.18).clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text("Welcome to DeskLink").font(.largeTitle.bold())
                Text("How will you use this Mac?").font(.title3).foregroundStyle(.secondary)
            }
            VStack(spacing: 12) {
                ForEach(MacRole.allCases) { role in
                    Button { choose(role) } label: { card(role) }.buttonStyle(.plain)
                }
            }
            Text("Install DeskLink on both Macs and choose a different option on each. You can change this later in Settings.")
                .font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func card(_ role: MacRole) -> some View {
        HStack(spacing: 16) {
            Image(systemName: role.symbol)
                .font(.system(size: 28)).foregroundStyle(Color.accentColor)
                .frame(width: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(role.title).font(.headline)
                Text(role.explanation).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
        }
        .padding(16)
        .contentShape(Rectangle())
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
    }
}

extension MacRole {
    var title: String {
        switch self {
        case .main: return "Main Mac"
        case .companion: return "Companion"
        }
    }

    var symbol: String {
        switch self {
        case .main: return "desktopcomputer"
        case .companion: return "laptopcomputer"
        }
    }

    var explanation: String {
        switch self {
        case .main: return "The Mac you work on. It gains an extra display."
        case .companion: return "Lends its display, keyboard, trackpad, microphone, and camera to your main Mac."
        }
    }
}
