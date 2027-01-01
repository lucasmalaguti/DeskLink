import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

final class PermissionCenter: ObservableObject {
    @Published private(set) var accessibilityGranted = false
    @Published private(set) var inputMonitoringGranted = false
    @Published private(set) var screenRecordingGranted = false

    /// What macOS calls the permission to control this Mac.
    static let accessibilityName: String = {
        if #available(macOS 27.3, *) { return "System & App Protection Override" }
        if #available(macOS 27, *) { return "Device Control and Data Access" }
        return "Accessibility"
    }()
    /// Chosen apps are not enough: the keyboard and trackpad serve all of them.
    static let accessibilityHint: String = {
        if #available(macOS 27.3, *) { return " When macOS asks, choose Override System Protections." }
        return ""
    }()

    func refresh() {
        accessibilityGranted = AXIsProcessTrusted()
        inputMonitoringGranted = CGPreflightListenEventAccess()
        screenRecordingGranted = CGPreflightScreenCaptureAccess()
        DeskLinkLogger.shared.info(
            "Permissions — Accessibility: \(accessibilityGranted), Input Monitoring: \(inputMonitoringGranted), Screen Recording: \(screenRecordingGranted)."
        )
    }

    func requestAccessibility() {
        let options = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
        ] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        scheduleRefresh()
    }

    func requestInputMonitoring() {
        _ = CGRequestListenEventAccess()
        scheduleRefresh()
    }

    func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        scheduleRefresh()
    }

    func openAccessibilitySettings() {
        openSettings("Privacy_Accessibility")
    }

    func openInputMonitoringSettings() {
        openSettings("Privacy_ListenEvent")
    }

    func openScreenRecordingSettings() {
        openSettings("Privacy_ScreenCapture")
    }

    private func openSettings(_ pane: String) {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") else {
            return
        }
        NSWorkspace.shared.open(url)
    }

    private func scheduleRefresh() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.refresh()
        }
    }
}
