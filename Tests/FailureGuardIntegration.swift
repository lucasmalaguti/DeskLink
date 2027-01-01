import AppKit
import Foundation

// A separate small app with the production guard. macOS opens it; it then fails or
// quits in one way, and whatever happens is written next to it.
final class DeskLinkLogger {
    static let shared = DeskLinkLogger()
    private let url = URL(fileURLWithPath: Bundle.main.bundlePath).deletingLastPathComponent().appendingPathComponent("journal")
    func info(_ message: String) { write("log: \(message)") }
    func warning(_ message: String) { write("log: \(message)") }
    func error(_ message: String) { write("log: \(message)") }
    func write(_ line: String) {
        let file = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        _ = (line + "\n").withCString { Darwin.write(file, $0, strlen($0)) }
        close(file)
    }
}

final class TestDelegate: NSObject, NSApplicationDelegate {
    let mode = UserDefaults.standard.string(forKey: "mode") ?? "reopened"
    lazy var failure = FailureGuard(isInstalled: mode != "elsewhere",
        watch: MainThreadWatch(interval: 0.3, limit: mode == "hangterm" ? 1_000 : 5) {
            DeskLinkLogger.shared.write("hung")
            _exit(70) // Production records a crash report here; a test must not.
        }, delay: { _ in 1 })

    func applicationDidFinishLaunching(_ notification: Notification) {
        DeskLinkLogger.shared.write("start \(mode) parent=\(getppid())")
        failure.start(); failure.start()
        func after(_ seconds: Double, _ work: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work) }
        func block() -> Never { while true { sleep(1) } }
        switch mode {
        case "kill", "elsewhere": after(0.7) { kill(getpid(), SIGKILL) }
        case "exit": after(0.7) { _exit(3) }
        case "hang": after(1) { block() }
        case "busy": after(0.7) { usleep(900_000) }; after(4) { NSApp.terminate(nil) }
        case "menu": // An open menu keeps the main thread in its own loop.
            Timer.scheduledTimer(withTimeInterval: 0.7, repeats: false) { _ in
                let end = Date(timeIntervalSinceNow: 4)
                let keepAlive = Timer(timeInterval: 0.1, repeats: true) { _ in }
                RunLoop.main.add(keepAlive, forMode: .eventTracking)
                while Date() < end { RunLoop.main.run(mode: .eventTracking, before: end) }
                keepAlive.invalidate()
                NSApp.terminate(nil)
            }
        case "quit": after(0.7) { NSApp.terminate(nil) }
        case "term": after(0.7) { kill(getpid(), SIGTERM) }
        case "hangterm": after(0.7) { DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { kill(getpid(), SIGTERM) }; block() }
        case "role": after(0.7) { self.failure.stop(); after(0.3) { kill(getpid(), SIGKILL) } }
        case "paused": after(6) { NSApp.terminate(nil) } // Stopped from outside meanwhile.
        case "orphan": after(7) { kill(getpid(), SIGKILL) } // Its guardian is ended from outside.
        default: after(0.7) { NSApp.terminate(nil) }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        failure.stop()
        DeskLinkLogger.shared.write("quit \(mode)")
    }
}

@main enum FailureGuardIntegration {
    static func main() {
        if CommandLine.arguments.contains("rules") { return rules() }
        let delegate = TestDelegate()
        NSApplication.shared.delegate = delegate
        NSApp.setActivationPolicy(.prohibited)
        NSApp.run()
    }

    static func rules() {
        func check(_ value: Bool, _ label: String) {
            guard value else { print("FAIL: \(label)"); exit(1) }
            print("PASS: \(label)")
        }
        let suite = "com.desklink.tests.guard.rules.\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        let start = Date(timeIntervalSince1970: 1_000_000)
        let counts = [0.0, 100, 200, 300].map { FailureGuard.recordReopening(in: defaults, now: start + $0) }
        check(counts == [1, 2, 3, 4], "Failures close together are counted")
        check(FailureGuard.recordReopening(in: defaults, now: start + 850) == 2, "Those of more than ten minutes ago are forgotten")
        check(FailureGuard.recordReopening(in: defaults, now: start - 5_000) == 1, "A clock set back does not count failures of the future")
        check([0, 1, 2].allSatisfy { FailureGuard.delay(afterFailures: $0) == 2 } && [3, 50].allSatisfy { FailureGuard.delay(afterFailures: $0) == 60 },
              "The first ones return in 2 s; repeated ones, once a minute")
        defaults.removePersistentDomain(forName: suite)
    }
}
