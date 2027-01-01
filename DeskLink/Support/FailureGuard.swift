import AppKit
import Foundation

/// The companion is the main Mac's keyboard: if DeskLink fails there, nobody may be able
/// to open it again. A small process of macOS itself (/bin/sh) waits at the end of a
/// pipe. When DeskLink disappears without having said that it is quitting, that
/// process opens it again. Nothing is installed, and quitting leaves nothing behind.
final class FailureGuard {
    /// Passed to a DeskLink opened this way, for that launch only.
    static let reopenedKey = "desklinkReopenedAfterFailure"
    static let historyKey = "desklinkFailureTimes"
    static let window: TimeInterval = 600

    private let appPath: String
    private let isInstalled: Bool
    private let defaults: UserDefaults
    private let delay: (Int) -> Int
    private let watch: MainThreadWatch
    private let queue = DispatchQueue(label: "com.desklink.failure-guard", qos: .utility)
    private var wanted = false // Queue only, as everything below.
    private var writeEnd: Int32 = -1
    private var guardian: DispatchSourceProcess?
    private var termination: DispatchSourceSignal?
    private var failures = 0

    init(appPath: String = Bundle.main.bundlePath, isInstalled: Bool? = nil, defaults: UserDefaults = .standard,
         watch: MainThreadWatch = MainThreadWatch(), delay: @escaping (Int) -> Int = FailureGuard.delay) {
        self.appPath = appPath
        // A copy being tried out elsewhere may be closed in any way.
        self.isInstalled = isInstalled ?? appPath.hasPrefix("/Applications/")
        self.defaults = defaults
        self.watch = watch
        self.delay = delay
    }

    /// Something which fails at every start must not keep the main Mac busy, but the
    /// user may have no other keyboard: it slows down and never gives up.
    static func delay(afterFailures count: Int) -> Int { count < 3 ? 2 : 60 }

    static func recordReopening(in defaults: UserDefaults, now: Date = Date()) -> Int {
        let stored = defaults.array(forKey: historyKey) as? [Date] ?? []
        let recent = stored.filter { $0 <= now && now.timeIntervalSince($0) < window } + [now]
        defaults.set(recent, forKey: historyKey)
        return recent.count
    }

    /// Main thread, as early as possible in a launch. Repeating it changes nothing.
    func start() {
        guard isInstalled else { return }
        queue.sync {
            guard !wanted else { return }
            wanted = true
            if termination == nil {
                if defaults.bool(forKey: Self.reopenedKey) {
                    failures = Self.recordReopening(in: defaults)
                    DeskLinkLogger.shared.warning("DeskLink reopened by itself after a failure (\(failures) in the last \(Int(Self.window / 60)) min).")
                }
                observeTermination()
            }
            openGuardian()
        }
        watch.start()
    }

    /// Quitting on purpose, or no longer the main Mac's receiver.
    func stop() {
        watch.stop()
        queue.sync { dismissGuardian() }
    }

    private func openGuardian() {
        var ends: [Int32] = [-1, -1]
        guard pipe(&ends) == 0 else { return report(errno) }
        // No other process may hold the writing end, or its closing would go unnoticed.
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(ends[1], F_SETNOSIGPIPE, 1)

        var actions: posix_spawn_file_actions_t?, attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }
        posix_spawn_file_actions_adddup2(&actions, ends[0], 0)
        for output in [Int32(1), 2] { posix_spawn_file_actions_addopen(&actions, output, "/dev/null", O_WRONLY, 0) }
        // Its own session: macOS ends the process group of an app together with it.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF))
        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        posix_spawnattr_setsigdefault(&attributes, &defaultSignals)

        let script = """
            read -r reason; [ "$reason" = quit ] && exit 0; sleep "$1"
            exec /usr/bin/open -g "$2" --args -\(Self.reopenedKey) YES -ApplePersistenceIgnoreState YES
            """
        let arguments = ["/bin/sh", "-c", script, "desklink-guardian", String(delay(failures)), appPath]
        var pointers: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        var environment: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin"), nil]
        defer { (pointers + environment).forEach { free($0) } }
        var child: pid_t = 0
        let status = posix_spawn(&child, "/bin/sh", &actions, &attributes, &pointers, &environment)
        close(ends[0])
        guard status == 0 else { close(ends[1]); return report(status) }
        writeEnd = ends[1]

        let source = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit, queue: queue)
        source.setEventHandler { [weak self] in
            var result: Int32 = 0
            waitpid(child, &result, WNOHANG)
            source.cancel()
            // It ended although nobody dismissed it: replace it, without insisting.
            guard let self, self.guardian === source else { return }
            close(self.writeEnd)
            self.writeEnd = -1
            self.guardian = nil
            self.queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self, self.wanted, self.writeEnd < 0 else { return }
                self.openGuardian()
            }
        }
        guardian = source
        source.resume()
    }

    private func dismissGuardian() {
        wanted = false
        guardian = nil
        guard writeEnd >= 0 else { return }
        _ = "quit\n".withCString { write(writeEnd, $0, 5) }
        close(writeEnd)
        writeEnd = -1
    }

    /// `kill` and Tools/install.sh ask an app which does not answer to end with this
    /// signal. It is a decision to quit, even when the main thread cannot take part.
    private func observeTermination() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
        source.setEventHandler { [weak self] in
            DeskLinkLogger.shared.info("The system asked DeskLink to quit.")
            self?.dismissGuardian()
            self?.watch.stop()
            DispatchQueue.main.async { NSApp.terminate(nil) }
            self?.queue.asyncAfter(deadline: .now() + 5) { _exit(0) }
        }
        termination = source
        source.resume()
    }

    private func report(_ code: Int32) {
        DeskLinkLogger.shared.warning("Reopening after a failure is not active: \(String(cString: strerror(code))).")
    }
}

/// Ends DeskLink when its main thread stops answering, which leaves the main Mac without
/// input just like a crash. macOS then records where it was stuck.
final class MainThreadWatch {
    private let interval: TimeInterval
    private let limit: Int
    private let onHang: () -> Void
    private let queue = DispatchQueue(label: "com.desklink.main-watch", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var waiting = 0
    private var answered = true
    /// While the app opens, macOS may be asking the user to unlock the keychain.
    private var armed = false

    /// Counts checks and not time: after sleep, or while stopped by a debugger, a
    /// single late check says nothing about the main thread.
    init(interval: TimeInterval = 5, limit: Int = 6, onHang: @escaping () -> Void = MainThreadWatch.fail) {
        self.interval = interval
        self.limit = limit
        self.onHang = onHang
    }

    func start() {
        queue.sync {
            guard timer == nil else { return }
            waiting = 0
            answered = true
            armed = false
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(Int(interval * 100)))
            timer.setEventHandler { [weak self] in self?.check() }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        queue.sync { timer?.cancel(); timer = nil }
    }

    private func check() {
        guard answered else {
            if armed { waiting += 1 }
            if waiting >= limit { timer?.cancel(); timer = nil; onHang() }
            return
        }
        waiting = 0
        answered = false
        DispatchQueue.main.async { [weak self] in
            self?.queue.async { self?.answered = true; self?.armed = true }
        }
    }

    static func fail() {
        DeskLinkLogger.shared.error("DeskLink stopped responding for about 30 s; quitting to reopen. The macOS report shows where it stopped.")
        sleep(1) // The log is written by another queue, which may be the one stuck.
        abort()
    }
}
