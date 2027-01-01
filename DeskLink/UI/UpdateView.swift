import AppKit
import SwiftUI

/// Above the pages, only while there is something to say.
struct UpdateBanner: View {
    @ObservedObject var updater: Updater
    /// Connecting, or with the main Mac asleep: what the button changes is not clear yet.
    let isSettling: Bool
    let hasSession: Bool

    var body: some View {
        if updater.isBusy || updater.offer != nil || !updater.problem.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: updater.problem.isEmpty ? "arrow.down.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(updater.problem.isEmpty ? Color.accentColor : .orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(.medium)
                    if !detail.isEmpty { Text(detail).font(.callout).foregroundStyle(.secondary) }
                    if case .downloading(let part) = updater.stage { ProgressView(value: part) }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                actions
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background((updater.problem.isEmpty ? Color.accentColor : .orange).opacity(0.1))
        }
    }

    @ViewBuilder private var actions: some View {
        if updater.isBusy {
            if updater.canCancel { Button("Cancel") { updater.cancel() } }
        } else if let offer = updater.offer {
            Button("What's New") { updater.openPage(of: offer.version) }.buttonStyle(.link)
            Button(UpdateText.button(offer, canInstall: updater.canInstall)) { updater.act(on: offer) }
                .buttonStyle(.borderedProminent)
                .disabled(isSettling)
        } else {
            Button("OK") { updater.dismissProblem() }
        }
    }

    private var title: String {
        if updater.isBusy { return UpdateText.progress(updater.stage) }
        if !updater.problem.isEmpty { return updater.problemTitle }
        return updater.offer.map { UpdateText.title($0, current: updater.current) } ?? ""
    }

    private var detail: String {
        if updater.isBusy { return updater.stage == .installing ? "It reopens by itself in a few seconds." : "" }
        if !updater.problem.isEmpty { return updater.problem }
        return updater.offer.map { UpdateText.detail($0, canInstall: updater.canInstall, session: !hasSession ? .none : updater.link() == nil ? .withOlderVersion : .ready) } ?? ""
    }
}

enum UpdateText {
    static func title(_ offer: Updater.Offer, current: AppVersion?) -> String {
        offer.here ? "DeskLink \(offer.version) is available" : "The other Mac has an older version of DeskLink"
    }

    enum Session { case none, withOlderVersion, ready }

    static func detail(_ offer: Updater.Offer, canInstall: Bool, session: Session) -> String {
        if offer.here, !canInstall { return "Download it and replace DeskLink on both Macs." }
        switch session {
        case .ready: return "The session stops for a few seconds and comes back by itself."
        case .withOlderVersion: return "The session stops for a few seconds. On the other Mac, this version must be installed by hand."
        case .none: return "To update both Macs at once, connect them first."
        }
    }

    static func button(_ offer: Updater.Offer, canInstall: Bool) -> String {
        if offer.here, !canInstall { return "Download" }
        return offer.here && offer.there ? "Update Both Macs" : offer.here ? "Update" : "Update the Other Mac"
    }

    static func menu(_ offer: Updater.Offer, canInstall: Bool) -> String {
        offer.here && !canInstall ? "Download DeskLink \(offer.version)…" : "\(button(offer, canInstall: canInstall)) to \(offer.version)…"
    }

    static func progress(_ stage: Updater.Stage) -> String {
        switch stage {
        case .downloading: return "Downloading the update…"
        case .waiting: return "Waiting for the other Mac…"
        case .installing: return "Installing the update…"
        case .idle, .checking: return ""
        }
    }
}

extension Updater {
    /// The page with what changed, and the download for copies which can't install.
    func openPage(of version: AppVersion) {
        if let page = UpdateSource.page(of: version) { NSWorkspace.shared.open(page) }
    }

    func act(on offer: Offer) {
        if offer.here, !canInstall { openPage(of: offer.version) } else { install() }
    }
}

struct UpdateSettings: View {
    @ObservedObject var updater: Updater

    var body: some View {
        Section("Updates") {
            Toggle(isOn: $updater.checksAutomatically) {
                Text("Check for updates every day")
                Text("DeskLink asks GitHub for the number of the latest version. It sends nothing about you or your Macs, and installs nothing until you say so.")
            }
            HStack {
                Text("Version \(DeskLinkLogger.appVersion)")
                Spacer()
                if updater.stage == .checking {
                    ProgressView().controlSize(.small)
                } else if updater.isUpToDate {
                    Text("This is the latest version.").foregroundStyle(.secondary)
                }
                Button("Check Now") { updater.check() }
                    .disabled(updater.isBusy || updater.stage == .checking)
            }
        }
    }
}
