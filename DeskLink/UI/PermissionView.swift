import SwiftUI

/// Shown only while something is missing: what is already allowed needs no attention.
struct PermissionRow: View {
    let title: String
    let explanation: String
    let request: () -> Void
    let openSettings: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(explanation).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Allow…", action: request)
            Button("Open Settings", action: openSettings)
        }
    }
}

/// How things are and the one thing to do about it, always in the same place.
struct StatusHeader<Actions: View>: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .background(tint.opacity(0.14), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.title3.weight(.semibold))
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) { actions }.fixedSize()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }
}

enum ControlPage: String {
    case connection = "Connection", display = "Display", media = "Mic & Camera", settings = "Settings"
}

struct PagePicker: View {
    @Binding var selection: ControlPage
    let pages: [ControlPage]

    var body: some View {
        Picker("Page", selection: $selection) {
            ForEach(pages, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, 20)
        .padding(.bottom, 4)
    }
}

/// Explains the row or section above it.
struct Note: View {
    let text: String
    var isWarning = false
    init(_ text: String, isWarning: Bool = false) { self.text = text; self.isWarning = isWarning }

    var body: some View {
        Group {
            if isWarning { Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            else { Text(text).foregroundStyle(.secondary) }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
