import AppKit
import CoreGraphics

/// Opt-in integration test: creates/removes real temporary virtual displays.
/// Run with AppKit's event loop, as the app does (a console-only test misses this regression).
@main
enum VirtualDisplayIntegration {
    static let suite = "com.desklink.tests.display.\(UUID().uuidString)"
    static let manager = VirtualDisplayManager(userDefaults: UserDefaults(suiteName: suite)!)
    static let requests = [
        DisplayRequest(pixelWidth: 2048, pixelHeight: 1280, refreshRate: 60, quality: .balanced),
        DisplayRequest(pixelWidth: 2048, pixelHeight: 1330, refreshRate: 120, quality: .quality),
        DisplayRequest(pixelWidth: 3024, pixelHeight: 1964, refreshRate: 120, quality: .quality),
        DisplayRequest(pixelWidth: 2048, pixelHeight: 1330, refreshRate: 120, quality: .quality, sharpWidth: 3024, sharpHeight: 1964)
    ]
    static var originalDisplays = Set<CGDirectDisplayID>()
    static var pass = 0
    static var cancelledCompletionCalled = false

    static func onlineDisplays() -> Set<CGDirectDisplayID> {
        var count: UInt32 = 0
        precondition(CGGetOnlineDisplayList(0, nil, &count) == .success)
        var list = [CGDirectDisplayID](repeating: 0, count: Int(count))
        precondition(CGGetOnlineDisplayList(count, &list, &count) == .success)
        return Set(list.prefix(Int(count)))
    }

    static func check(_ success: Bool, _ message: String) {
        print("\(success ? "PASS" : "FAIL"): \(message)")
        fflush(stdout)
        if !success { manager.destroy(); UserDefaults.standard.removePersistentDomain(forName: suite); exit(1) }
    }

    static func main() {
        _ = NSApplication.shared
        _ = NSScreen.screens
        originalDisplays = onlineDisplays()
        DispatchQueue.main.async {
            manager.create(for: requests[0]) { _ in cancelledCompletionCalled = true }
            manager.destroy()
            runCreation()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
            check(false, "Integration test exceeded its deadline")
        }
        NSApp.run()
    }

    static func runCreation() {
        let request = requests[pass]
        manager.create(for: request) { result in
            switch result {
            case .failure(let error):
                check(false, "\(request.summary) creation: \(error.localizedDescription)")
            case .success(let id):
                pass += 1
                let mode = CGDisplayCopyDisplayMode(id)
                check(mode.map { request.matchesMode(width: $0.width, height: $0.height, pixelWidth: $0.pixelWidth,
                                                     pixelHeight: $0.pixelHeight, refreshRate: $0.refreshRate) } ?? false,
                      "Cycle \(pass): real display is using \(request.summary), \(mode?.pixelWidth ?? 0) pixels wide; reported rate \(mode?.refreshRate ?? 0) Hz")
                check(onlineDisplays() == originalDisplays.union([id]), "Only the temporary display was added")
                check(!cancelledCompletionCalled, "Cancelled creation cannot finish a later connection")
                manager.destroy()
                awaitRemoval(deadline: ProcessInfo.processInfo.systemUptime + 4)
            }
        }
    }

    static func awaitRemoval(deadline: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            let current = onlineDisplays()
            if current != originalDisplays && ProcessInfo.processInfo.systemUptime < deadline {
                awaitRemoval(deadline: deadline)
                return
            }
            check(current == originalDisplays, "Temporary display removed; original displays preserved (before: \(originalDisplays.sorted()), after: \(current.sorted()))")
            if pass < requests.count { runCreation() }
            else {
                UserDefaults.standard.removePersistentDomain(forName: suite)
                print("Virtual display integration passed: 60-Hz Air, two 120-Hz Pro resolutions and a sharp one, plus cancellation/replacement.")
                exit(0)
            }
        }
    }
}
