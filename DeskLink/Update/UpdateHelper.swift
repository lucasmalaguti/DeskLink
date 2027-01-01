import Darwin
import Foundation

/// The new version before it is installed, started by the one it replaces. It never opens a
/// window, and leaves everything as it was unless the new version proves that it opens.
enum UpdateHelper {
    enum Mode: String {
        case install
        /// In the previous version, when it returns: takes its keys back.
        case keys
    }
    static let argument = "--desklink-update"
    /// Given to an app opened by this helper, for that launch only.
    static let failedKey = "desklinkUpdateFailed"
    static let resumeKey = "desklinkResumeOnLaunch"

    struct Settings {
        var requirement = UpdatePackage.project
        /// Opening may take long right after an update, while macOS checks the new app.
        var launchLimit: TimeInterval = 60
        var quitLimit: TimeInterval = 60
        var saveKeys: ([String: Data]) -> Bool = PairingStore.keep
        var tickets = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DeskLink", isDirectory: true)
    }

    /// First thing in the app. Returns unless this process was started as a helper.
    static func runIfAsked(_ settings: Settings = Settings()) {
        let arguments = CommandLine.arguments
        guard arguments.count == 3, arguments[1] == argument else { return }
        DeskLinkLogger.isHelper = true
        signal(SIGPIPE, SIG_IGN) // The other side may quit while being answered.
        KeychainMayAsk(false)
        var done = false
        switch Mode(rawValue: arguments[2]) {
        case .install: done = install(settings)
        case .keys: done = takeKeys(settings)
        case nil: break
        }
        DeskLinkLogger.shared.flush()
        exit(done ? 0 : 1)
    }

    /// The app, in any version, once it is open and answering. It may not be the launch made by
    /// the helper: FailureGuard opens the app again if that one failed.
    static func confirmLaunch(_ settings: Settings = Settings()) {
        guard let expected = Turn.expectation(in: settings.tickets) else {
            // Nobody is working: this was left by an interruption, such as a power failure.
            let app = Bundle.main.bundleURL, left = place(beside: app)
            if app.pathExtension == "app", app != left { try? FileManager.default.removeItem(at: left) }
            return
        }
        // Only a name this helper could have chosen becomes part of a path.
        let words = expected.split(separator: " ").map(String.init)
        guard words.count == 2, let ticket = UUID(uuidString: words[0]), let version = AppVersion(words[1]),
              version == AppVersion.current else { return }
        try? Data().write(to: file(for: ticket, in: settings))
    }

    static func place(beside app: URL) -> URL {
        app.deletingLastPathComponent().appendingPathComponent(".DeskLink-update.app", isDirectory: true)
    }

    private static func file(for ticket: UUID, in settings: Settings) -> URL {
        settings.tickets.appendingPathComponent("Opened-\(ticket.uuidString)")
    }

    /// One helper works at a time, and the app can see that one does and which launch it is
    /// waiting for. The kernel ends the turn together with the process, whatever happens.
    private final class Turn {
        private let file: Int32

        init?(in folder: URL, waiting seconds: TimeInterval = 10) {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = Darwin.open(Self.path(in: folder), O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard file >= 0 else { return nil }
            guard UpdateHelper.wait(upTo: seconds, until: { flock(file, LOCK_EX | LOCK_NB) == 0 }) else {
                close(file)
                return nil
            }
            self.file = file
            expect("")
        }

        deinit { close(file) }

        func expect(_ launch: String) {
            ftruncate(file, 0)
            _ = launch.utf8CString.withUnsafeBytes { pwrite(file, $0.baseAddress, $0.count - 1, 0) }
        }

        /// Nil when nobody is working.
        static func expectation(in folder: URL) -> String? {
            let file = Darwin.open(path(in: folder), O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard file >= 0 else { return nil }
            defer { close(file) }
            guard flock(file, LOCK_SH | LOCK_NB) != 0 else { return nil }
            var text = [UInt8](repeating: 0, count: 128)
            let count = pread(file, &text, text.count, 0)
            return String(decoding: text.prefix(max(0, count)), as: UTF8.self)
        }

        private static func path(in folder: URL) -> String { folder.appendingPathComponent("Update.lock").path }
    }

    private static func order() -> UpdateOrder? {
        readLine().flatMap { try? JSONDecoder().decode(UpdateOrder.self, from: Data($0.utf8)) }
    }

    private static func answer(_ answer: UpdateAnswer) {
        print(answer.rawValue)
        fflush(stdout)
    }

    private static func takeKeys(_ settings: Settings) -> Bool {
        guard let name = order()?.keys, let keys = KeyHandover.ask(name, signedBy: settings.requirement) else { return false }
        return settings.saveKeys(keys)
    }

    private static func install(_ settings: Settings) -> Bool {
        let files = FileManager.default, log = DeskLinkLogger.shared, new = Bundle.main.bundleURL
        guard let path = order()?.target else { return false }
        let target = URL(fileURLWithPath: path, isDirectory: true)
        let beside = place(beside: target)
        // There, the app which is open would be the first thing to be removed.
        guard target.lastPathComponent != beside.lastPathComponent, let turn = Turn(in: settings.tickets) else { return false }
        var keepsBeside = false
        defer { if !keepsBeside { try? files.removeItem(at: beside) } }

        // Whoever starts this can only replace DeskLink by a newer DeskLink.
        let version: AppVersion
        do {
            version = try UpdatePackage.check(new, signedBy: settings.requirement)
            guard try UpdatePackage.check(target, signedBy: settings.requirement) < version else { throw UpdateProblem.notNewer }
            try? files.removeItem(at: beside)
            try files.copyItem(at: new, to: beside)
            try UpdatePackage.check(beside, signedBy: settings.requirement)
        } catch {
            log.warning("Update: not prepared (\(error)).")
            return false
        }
        answer(.ready)

        guard let order = order(), order.cancels != true else { return false }
        var keys: [String: Data] = [:]
        if let name = order.keys {
            guard let given = KeyHandover.ask(name, signedBy: settings.requirement) else {
                log.warning("Update: stopped, the pairing keys were not handed over.")
                return false
            }
            keys = given
        }
        answer(.quit)
        guard waitForTheAppToQuit(upTo: settings.quitLimit) else {
            log.info("Update: stopped, DeskLink stays open.")
            return false
        }

        let arguments = order.resumes == true ? ["-\(resumeKey)", "YES"] : []
        defer { removeDownload(of: new) }
        // Much may have happened while the other Mac was getting ready.
        func verified(_ app: URL) -> AppVersion? { try? UpdatePackage.check(app, signedBy: settings.requirement) }
        guard verified(beside) == version, let installed = verified(target), installed < version else {
            log.error("Update: stopped, something changed the app or the new version after they were checked.")
            open(target, arguments + ["-\(failedKey)", "\(version)"])
            return false
        }
        guard exchange(beside, target) else {
            log.error("Update: macOS did not allow the app to be replaced (\(String(cString: strerror(errno)))).")
            open(target, arguments + ["-\(failedKey)", "\(version)"])
            return false
        }
        // From here on `beside` holds the previous version.
        guard verified(target) == version else {
            log.error("Update: stopped, the new version changed as it was put in place.")
            keepsBeside = !exchange(beside, target)
            open(keepsBeside ? beside : target, arguments + ["-\(failedKey)", "\(version)"])
            return false
        }
        if !keys.isEmpty, !settings.saveKeys(keys) { log.warning("Update: Keychain may ask for the password once.") }
        let ticket = UUID(), confirmation = file(for: ticket, in: settings)
        defer { try? files.removeItem(at: confirmation) }
        turn.expect("\(ticket.uuidString) \(version)")
        let began = ProcessInfo.processInfo.systemUptime
        let time = { String(format: "%.1f s", ProcessInfo.processInfo.systemUptime - began) }
        open(target, arguments)
        if wait(upTo: settings.launchLimit, until: { files.fileExists(atPath: confirmation.path) }) {
            log.info("Update: DeskLink \(version) is installed and open (\(time())).")
            return true
        }

        turn.expect("")
        let state = processes(of: target).isEmpty ? "is not running" : "is running, but doesn't answer"
        log.error("Update: DeskLink \(version) \(state) after \(time()). The previous version returns.")
        guard files.fileExists(atPath: beside.path) else {
            log.error("Update: it is no longer there, so the new version stays.")
            return false
        }
        end(target)
        keepsBeside = !exchange(beside, target)
        if keepsBeside { log.error("Update: the previous version opens from \(beside.path) (\(String(cString: strerror(errno)))).") }
        let previous = keepsBeside ? beside : target
        if !keys.isEmpty { giveBack(keys, to: previous, settings) }
        open(previous, arguments + ["-\(failedKey)", "\(version)"])
        return false
    }

    /// The folder made by UpdateInstaller, which quit before it could remove it.
    private static func removeDownload(of app: URL) {
        let folder = app.deletingLastPathComponent().deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent(UpdateInstaller.packageName).path) else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// The running app holds the other end of our input, which closes when it is gone. This
    /// process then loses its parent too. Anything written there means that the app gave up.
    private static func waitForTheAppToQuit(upTo seconds: TimeInterval) -> Bool {
        var end = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let limit = ProcessInfo.processInfo.systemUptime + seconds
        while ProcessInfo.processInfo.systemUptime < limit {
            guard poll(&end, 1, 500) > 0 else { continue }
            var byte: UInt8 = 0
            if read(STDIN_FILENO, &byte, 1) > 0 { return false }
            return wait(upTo: 10, until: { getppid() == 1 })
        }
        return false
    }

    /// In a single step: at no moment is there no DeskLink in Applications.
    private static func exchange(_ one: URL, _ other: URL) -> Bool {
        renamex_np(one.path, other.path, UInt32(RENAME_SWAP)) == 0
    }

    /// Nobody else will open DeskLink here, so a refusal is not the end.
    private static func open(_ app: URL, _ arguments: [String]) {
        for pause in [1, 3, 5, 0] as [UInt32] {
            let open = Process()
            open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            // Always a new process: for a moment, macOS may still list the one which has just quit.
            open.arguments = ["-n", app.path, "--args"] + arguments
            open.standardError = FileHandle.nullDevice
            guard (try? open.run()) != nil else { continue }
            guard wait(upTo: 30, until: { !open.isRunning }) else {
                DeskLinkLogger.shared.warning("Update: macOS is taking long to open DeskLink.")
                return open.terminate()
            }
            guard open.terminationStatus != 0 else { return }
            DeskLinkLogger.shared.warning("Update: macOS did not open DeskLink (\(open.terminationStatus)).")
            sleep(pause)
        }
    }

    /// Sleep doesn't count: a closed lid is not a version which fails to open.
    private static func wait(upTo seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let limit = ProcessInfo.processInfo.systemUptime + seconds
        while !done() {
            guard ProcessInfo.processInfo.systemUptime < limit else { return false }
            usleep(200_000)
        }
        return true
    }

    /// Asks first: an app which is only slow should release the display and the input.
    private static func end(_ app: URL) {
        for signal in [SIGTERM, SIGKILL] {
            processes(of: app).forEach { kill($0, signal) }
            if wait(upTo: 7, until: { processes(of: app).isEmpty }) { return }
        }
    }

    private static func processes(of app: URL) -> [pid_t] {
        // As the kernel writes it, which Foundation does not.
        guard let path = Bundle(url: app)?.executableURL?.path, let real = realpath(path, nil) else { return [] }
        defer { free(real) }
        let executable = String(cString: real)
        var all = [pid_t](repeating: 0, count: 8_192)
        let count = Int(proc_listallpids(&all, Int32(all.count * MemoryLayout<pid_t>.size)))
        return all.prefix(max(0, count)).filter { pid in
            guard pid > 0, pid != getpid() else { return false }
            var path = [CChar](repeating: 0, count: 4_096)
            return proc_pidpath(pid, &path, UInt32(path.count)) > 0 && String(cString: path) == executable
        }
    }

    /// Saved by this version, the keys are closed to the previous one: it takes them itself.
    private static func giveBack(_ keys: [String: Data], to app: URL, _ settings: Settings) {
        guard let offer = KeyOffer(keys, signedBy: settings.requirement), let executable = Bundle(url: app)?.executableURL,
              let previous = GenuineProcess(executable, [argument, Mode.keys.rawValue], signedBy: settings.requirement) else { return }
        let taken = previous.send(UpdateOrder(keys: offer.name)) && offer.serve()
        if !previous.finish(within: 20) || !taken { DeskLinkLogger.shared.warning("Update: Keychain may ask for the password once.") }
    }
}
