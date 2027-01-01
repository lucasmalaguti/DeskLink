import Foundation
import Security

// A small app with DeskLink's real updating code. Each copy, in a temporary folder, is opened
// by macOS, updates itself from a local server and writes what happened in a journal.

final class DeskLinkLogger {
    static let shared = DeskLinkLogger()
    static var isHelper = false
    func info(_ text: String) { TestApp.note("log: \(text)") }
    func warning(_ text: String) { info(text) }
    func error(_ text: String) { info(text) }
    func flush() {}
}

@main
enum TestApp {
    static let information = Bundle.main.infoDictionary ?? [:]
    static let id = Bundle.main.bundleIdentifier ?? "none"
    static let mode = information["TestMode"] as? String ?? ""
    static let folder = information["TestFolder"] as? String ?? "/tmp"
    static let requirement = signed(id)
    /// By the certificate made for this run: a real one, unlike an ad hoc signature, stays the
    /// same from one version to the next, and Keychain treats the two cases differently.
    static func signed(_ id: String) -> String { "identifier \"\(id)\" and certificate leaf = H\"\(information["TestCertificate"] ?? "")\"" }

    static let apps = folder + "/apps"
    static let key = Data(repeating: 7, count: 32)

    static func note(_ text: String) {
        guard let file = FileHandle(forWritingAtPath: folder + "/journal") else { return }
        file.seekToEndOfFile()
        file.write(Data((text + "\n").utf8))
    }

    static func main() {
        let arguments = CommandLine.arguments
        if arguments.count == 3, arguments[1] == "rules" { return UpdateTests.runAll(server: arguments[2]) }
        KeychainMayAsk(false)
        PairingStore.service = id // Never DeskLink's own item.
        var settings = UpdateHelper.Settings()
        settings.requirement = requirement
        settings.launchLimit = 15 // macOS checks new apps one after the other before they start, and here there are many.
        settings.quitLimit = 2
        settings.tickets = URL(fileURLWithPath: folder)
        UpdateHelper.runIfAsked(settings)
        if arguments.count == 3, arguments[1] == "steal" { return steal(from: arguments[2]) }
        if arguments.count == 2, arguments[1] == "offer" { return offer() }
        if arguments.count == 2, arguments[1] == "save" { return print(PairingStore.save(key, account: "receiver")) }
        if arguments.count == 2, arguments[1] == "own" {
            // Never with a question: that is what "may ask" is for.
            let before = PairingStore.allKeys(isMainMac: true) != nil, saved = PairingStore.save(key, account: "receiver")
            let after = PairingStore.allKeys(isMainMac: true)?["receiver"] == key
            PairingStore.remove("receiver")
            return print("readable \(before), saved \(saved), readable \(after)")
        }
        if arguments.count == 2, arguments[1] == "ran" { return note("ran, by itself \(responsible(for: getpid()) == getpid())") }
        if arguments.count == 3, arguments[1] == "start" { return start(arguments[2]) }

        let defaults = UserDefaults.standard, version = AppVersion.current!
        let failed = defaults.string(forKey: UpdateHelper.failedKey)
        note("open \(version) resume=\(defaults.bool(forKey: UpdateHelper.resumeKey)) failed=\(failed ?? "no")")
        if information["TestShuts"] != nil { chmod(apps, 0o555); exit(1) } // Nothing can be exchanged any more.
        if information["TestBreaks"] != nil { exit(1) }
        if information["TestStumbles"] != nil, !FileManager.default.fileExists(atPath: folder + "/stumbled") {
            // Fails once, and is opened again as FailureGuard does.
            FileManager.default.createFile(atPath: folder + "/stumbled", contents: nil)
            let shell = Process()
            shell.executableURL = URL(fileURLWithPath: "/bin/sh")
            shell.arguments = ["-c", "sleep 1; /usr/bin/open -g \"$0\"", Bundle.main.bundlePath]
            try! shell.run()
            exit(1)
        }
        if information["TestHangs"] != nil { sleep(60); exit(1) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { UpdateHelper.confirmLaunch(settings) }
        if version == AppVersion("1.0.0"), failed == nil {
            update()
        } else {
            chmod(apps, 0o755)
            if mode == "stuck" { note("can replace \(UpdateInstaller.canReplace(signedBy: requirement))") }
            note("keys \(PairingStore.read("receiver") == key)")
            PairingStore.remove("receiver")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { note("end"); exit(0) }
        }
        RunLoop.main.run()
    }

    private static var installer: UpdateInstaller!

    private static func update() {
        if mode != "sealed" { _ = PairingStore.save(key, account: "receiver") }
        note("can replace \(UpdateInstaller.canReplace(signedBy: requirement))")
        installer = UpdateInstaller(current: .current!, source: UpdateSource(repository: information["TestServer"] as! String),
                                    signedBy: requirement, keys: {
            // Without keys there is no handover, which would notice the change by itself.
            mode == "overtaken" ? [:] : PairingStore.allKeys(isMainMac: true)
        })
        installer.prepare(AppVersion("1.1.0")!, progress: { _ in }) { result in
            // macOS lets nobody list the place where this is: the script looks for it by name.
            try? installer.folder?.path.write(toFile: folder + "/download", atomically: true, encoding: .utf8)
            if case .failure(let problem) = result { note("refused \(problem.rawValue)"); return finish() }
            note("prepared")
            if mode == "cancel" {
                installer.cancel()
                return DispatchQueue.main.asyncAfter(deadline: .now() + 1) { finish() }
            }
            // While the other Mac gets ready, somebody changes the new version, or this one.
            if mode == "planted", let file = FileHandle(forWritingAtPath: apps + "/.DeskLink-update.app/Contents/MacOS/test") {
                file.seekToEndOfFile(); file.write(Data("x".utf8)); try? file.close()
            }
            if mode == "overtaken" {
                try! FileManager.default.removeItem(atPath: apps + "/DeskLink.app")
                try! FileManager.default.copyItem(atPath: folder + "/newer/DeskLink.app", toPath: apps + "/DeskLink.app")
            }
            installer.install(resuming: true) { result in
                if case .failure(let problem) = result { note("not installed \(problem.rawValue)"); return finish() }
                if mode == "regret" {
                    installer.cancel() // After the last answer, and still open.
                    return DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { finish() }
                }
                if mode == "stays" { return DispatchQueue.main.asyncAfter(deadline: .now() + 4) { finish() } }
                if mode == "shut" { chmod(apps, 0o555) }
                note("quits")
                exit(0)
            }
        }
    }

    private static func finish() {
        installer.cancel() // As the updater does when it ends.
        note("keys \(PairingStore.read("receiver") == key)")
        PairingStore.remove("receiver")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { note("end"); exit(0) }
    }

    /// The process whose permissions macOS applies.
    private static func responsible(for process: pid_t) -> pid_t {
        typealias Function = @convention(c) (pid_t) -> pid_t
        return unsafeBitCast(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid"), to: Function.self)(process)
    }

    /// Starts another app as the new version, and lets it finish if it is allowed to run.
    private static func start(_ app: String) {
        let process = GenuineProcess(Bundle(path: app)!.executableURL!, ["ran"], signedBy: requirement)
        print(process.map { "started, finished \($0.finish(within: 5))" } ?? "not run")
    }

    /// Run from a copy with another signature.
    private static func steal(from name: String) {
        let port = KernelPortFind(name), answers = KernelPortCreate(nil)
        var bytes = [UInt8](repeating: 0, count: Int(KERNEL_MESSAGE_CAPACITY)), sender = audit_token_t(), answer = mach_port_t(0)
        let sent = KernelMessageSend(port, answers)
        let received = KernelMessageReceive(answers, &bytes, 1_500, &sender, &answer)
        print("asked \(sent), received \(max(received, 0)) bytes")
    }

    /// Offers a key for three seconds to whoever asks, as the version which leaves does.
    private static func offer() {
        let expected = information["TestVictim"] as? String ?? id
        let offer = KeyOffer(["receiver": Data(repeating: 9, count: 32)], signedBy: signed(expected))!
        print(offer.name)
        fflush(stdout)
        print("given \(offer.serve(for: 3))")
    }
}
