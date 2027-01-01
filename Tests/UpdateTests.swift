import Foundation

// What decides, without installing: versions, addresses, answers from a server and the
// conversation between two Macs.

private final class FakeWork: UpdateWorking {
    var prepared: AppVersion?
    var installed: Bool?
    var cancelled = 0
    var result: Result<Void, UpdateProblem> = .success(())
    var installResult: Result<Void, UpdateProblem> = .success(())
    var finish: (() -> Void)?
    var waits = false

    func prepare(_ version: AppVersion, progress: @escaping (Double) -> Void,
                 completion: @escaping (Result<Void, UpdateProblem>) -> Void) {
        prepared = version
        progress(0.5)
        finish = { [result] in completion(result) }
        if !waits { DispatchQueue.main.async { self.finish?() } }
    }
    func install(resuming: Bool, completion: @escaping (Result<Void, UpdateProblem>) -> Void) {
        installed = resuming
        DispatchQueue.main.async { completion(self.installResult) }
    }
    func cancel() { cancelled += 1 }
}

/// Preferences which leave no file on this Mac.
private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
}

/// A Mac with its updater, and the messages it has sent.
private final class FakeMac {
    let work = FakeWork(), updater: Updater
    var sent: [UpdateMessage] = []
    var quits = 0
    weak var other: FakeMac?
    var connected = true
    /// A message of this kind never arrives.
    var loses: UpdateMessage.Step?
    /// macOS doesn't quit an app which is asking something.
    var refusesToQuit = false

    init(_ version: String, isMain: Bool, latest: String? = nil, installs: Bool = true) {
        let defaults = MemoryDefaults()
        if let latest { defaults.set(latest, forKey: Updater.latestKey) }
        updater = Updater(current: AppVersion(version), source: UpdateSource(repository: "http://127.0.0.1:1"),
                          work: installs ? work : nil, defaults: defaults, patience: 0.5, quitPatience: 0.8, farewell: 0.05)
        updater.link = { [weak self] in
            guard let self, connected, let other, other.connected, let version = other.updater.current else { return nil }
            return Updater.Link(version: version, isMainMac: !isMain) { message in
                self.sent.append(message)
                guard message.step != self.loses else { return }
                DispatchQueue.main.async { if other.connected { other.updater.received(message) } }
            }
        }
        updater.quit = { [weak self] in
            guard let self, !refusesToQuit else { return }
            quits += 1
            connected = false
            DispatchQueue.main.async { self.other?.updater.linkChanged() }
        }
        updater.resumesSession = { !isMain }
    }
    var steps: [UpdateMessage.Step] { sent.map(\.step) }
}

private func pair(_ main: FakeMac, _ companion: FakeMac) { main.other = companion; companion.other = main }

enum UpdateTests {
    private static var checks = 0
    private static func check(_ condition: @autoclosure () -> Bool, _ name: String) {
        guard condition() else { print("FAIL: \(name)"); exit(1) }
        checks += 1
        print("PASS: \(name)")
    }
    private static func run(_ seconds: TimeInterval = 0.2) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    private static func wait(_ seconds: TimeInterval = 5, _ done: () -> Bool) {
        let limit = Date().addingTimeInterval(seconds)
        while !done(), Date() < limit { run(0.01) }
    }

    static func runAll(server: String) {
        versions()
        offers()
        together()
        refusals()
        answers(from: server)
        print("PASS: \(checks) update checks")
    }

    private static func versions() {
        check(AppVersion("0.9.0")! < AppVersion("0.10.0")! && AppVersion("0.10.0")! < AppVersion("1.0.0")!, "Versions compare by number, not by text")
        check(AppVersion("12.0.345")?.description == "12.0.345", "A version is written as it was read")
        let wrong = ["", "1", "1.2", "1.2.3.4", "1.2.x", "v1.2.3", "1.2.3-beta", "1.2.03", "1..3", " 1.2.3", "1.2.3\n", "+1.2.3",
                     "-1.2.3", "1.2.99999", "../1.2.3", "1.2.3/..", "١.٢.٣", "1.2.3?x"]
        check(wrong.allSatisfy { AppVersion($0) == nil }, "Nothing else is a version, so nothing else gets into an address")
        let home = "https://github.com/lucasmalaguti/DeskLink"
        check(UpdateSource.repository == home && UpdateSource.package(of: AppVersion("1.2.3")!)?.absoluteString
              == home + "/releases/download/v1.2.3/DeskLink-1.2.3.zip", "The package comes from the project's page")
        check(UpdateSource.version(inAddress: home + "/releases/tag/v1.2.3") == AppVersion("1.2.3"), "The latest version is read from its address")
        let strange = [nil, home + "/releases", home + "/releases/tag/1.2.3", home + "/releases/tag/v1.2.3/x",
                       "http://github.com/lucasmalaguti/DeskLink/releases/tag/v1.2.3", "https://github.com/other/DeskLink/releases/tag/v1.2.3",
                       "https://github.com.example.com/lucasmalaguti/DeskLink/releases/tag/v1.2.3"]
        check(strange.allSatisfy { UpdateSource.version(inAddress: $0) == nil }, "Any other address says nothing")
        let later = Data(#"{"step":"failed","version":"1.0.0","problem":"somethingNew","extra":1}"#.utf8)
        check((try? JSONDecoder().decode(UpdateMessage.self, from: later))?.problem == .notInstalled, "A reason from a later version is still a failure")
        check((try? JSONDecoder().decode(UpdateMessage.self, from: Data(#"{"step":"erase","version":"1.0.0"}"#.utf8))) == nil, "An unknown step is ignored")
    }

    private static func offers() {
        let alone = FakeMac("0.9.0", isMain: true, latest: "0.9.1")
        check(alone.updater.offer == .init(version: AppVersion("0.9.1")!, here: true, there: false), "A known new version is offered again after opening")
        check(FakeMac("0.9.1", isMain: true, latest: "0.9.1").updater.offer == nil, "The same version is not offered")
        check(FakeMac("0.9.2", isMain: true, latest: "0.9.1").updater.offer == nil, "An older version is never offered")
        let main = FakeMac("0.9.0", isMain: true), companion = FakeMac("0.9.1", isMain: false)
        pair(main, companion)
        check(main.updater.offer == .init(version: AppVersion("0.9.1")!, here: true, there: false)
              && companion.updater.offer == .init(version: AppVersion("0.9.1")!, here: false, there: true), "Two versions in a session: both Macs say which one is behind")
        alone.updater.install(); run()
        check(alone.work.installed == false && alone.quits == 1 && alone.sent.isEmpty, "A Mac alone installs and quits")
        check(FakeMac("0.9.0", isMain: true).updater.checksAutomatically, "Checks every day unless told otherwise")
    }

    private static func together() {
        var main = FakeMac("0.9.0", isMain: true, latest: "0.9.1"), companion = FakeMac("0.9.0", isMain: false)
        pair(main, companion)
        main.updater.install(); wait { main.quits == 1 && companion.quits == 1 }
        check(main.quits == 1 && companion.quits == 1 && main.work.installed == false && companion.work.installed == true, "One click on the main Mac changes both, and only the companion resumes the session")
        check(main.steps == [.prepare, .install] && companion.steps == [.ready, .installing], "Each step waits for the other Mac")

        main = FakeMac("0.9.0", isMain: true); companion = FakeMac("0.9.0", isMain: false, latest: "0.9.1")
        pair(main, companion)
        companion.updater.install(); wait { main.quits == 1 && companion.quits == 1 }
        check(main.quits == 1 && companion.quits == 1 && companion.work.installed == true, "One click on the companion does the same")

        main = FakeMac("0.9.0", isMain: true, latest: "0.9.1"); companion = FakeMac("0.9.0", isMain: false)
        pair(main, companion); companion.work.waits = true
        main.updater.install(); run()
        check(main.updater.stage == .waiting && main.work.installed == nil && main.quits == 0, "The faster Mac waits: nothing is installed yet")
        companion.work.finish?(); wait { main.quits == 1 && companion.quits == 1 }
        check(main.quits == 1 && companion.quits == 1, "It goes on when the slower one is ready")

        main = FakeMac("0.9.0", isMain: true, latest: "0.9.1"); companion = FakeMac("0.9.0", isMain: false, latest: "0.9.1")
        pair(main, companion)
        main.updater.install(); companion.updater.install(); wait { main.quits == 1 && companion.quits == 1 }
        run()
        check(main.quits == 1 && companion.quits == 1 && main.steps.filter { $0 == .install }.count == 1 && !companion.steps.contains(.install), "Pressed on both at once: one leads, and each installs once")

        main = FakeMac("0.9.0", isMain: true); companion = FakeMac("0.9.1", isMain: false)
        pair(main, companion)
        companion.updater.install(); wait { main.quits == 1 && !companion.updater.isBusy }
        check(main.quits == 1 && companion.quits == 0 && companion.work.prepared == nil && companion.updater.problem.isEmpty, "Only the Mac which is behind changes")
    }

    private static func refusals() {
        func macs() -> (FakeMac, FakeMac) {
            let main = FakeMac("0.9.0", isMain: true, latest: "0.9.1"), companion = FakeMac("0.9.0", isMain: false)
            pair(main, companion)
            return (main, companion)
        }
        func untouched(_ macs: FakeMac...) -> Bool { macs.allSatisfy { $0.quits == 0 && !$0.updater.isBusy && $0.updater.stage == .idle } }

        var (main, companion) = macs()
        companion.work.result = .failure(.damaged); main.updater.install(); run()
        check(untouched(main, companion) && main.work.installed == nil && main.updater.problem.contains("the other Mac") && companion.updater.problem.contains("this Mac"), "Refused on one Mac: neither changes, and each says where")
        check(main.work.cancelled > 0 && companion.work.cancelled > 0, "Both throw away what they had prepared")

        (main, companion) = macs()
        main.work.result = .failure(.offline); main.updater.install(); run()
        check(untouched(main, companion) && companion.work.installed == nil, "No internet on the first Mac: neither changes")

        (main, companion) = macs()
        companion.work.waits = true; main.updater.install(); run()
        main.updater.cancel(); run()
        check(untouched(main, companion) && main.updater.problem.isEmpty && !companion.updater.problem.isEmpty, "Cancelled on one Mac stops both")
        companion.work.finish?(); run()
        check(untouched(main, companion), "A download which ends after that changes nothing")

        (main, companion) = macs()
        companion.work.waits = true; main.updater.install(); run()
        companion.connected = false; main.updater.linkChanged(); companion.updater.linkChanged(); run()
        check(untouched(main, companion) && main.work.installed == nil, "The session ends while preparing: neither changes")

        (main, companion) = macs()
        companion.work.installResult = .failure(.notInstalled); main.updater.install(); run()
        check(untouched(main, companion) && main.work.installed == nil, "The first to install fails: the other keeps its version")

        (main, companion) = macs()
        main.work.installResult = .failure(.notInstalled); main.updater.install(); run(1)
        check(untouched(main, companion) && companion.work.installed == true && companion.work.cancelled > 0, "The last to install fails: the first, about to quit, stays open")

        (main, companion) = macs()
        companion.refusesToQuit = true; main.updater.install(); run(1.2)
        check(companion.quits == 0 && !companion.updater.isBusy && companion.updater.problem.contains("couldn't quit"), "An app which doesn't quit says so, and can try again")

        (main, companion) = macs()
        main.work.waits = true; main.updater.install(); run()
        check(companion.updater.canCancel && companion.updater.stage == .waiting, "The Mac which was asked can cancel too")
        companion.updater.cancel(); run()
        check(untouched(main, companion) && main.updater.problem.contains("cancelled on the other Mac"), "and that stops the one which asked")

        (main, companion) = macs()
        companion.loses = .cancel; main.work.waits = true; main.updater.install(); run()
        companion.updater.cancel(); main.work.finish?(); run()
        check(untouched(main, companion) && main.work.installed == nil, "Cancelled just as the other Mac goes on: it learns at once, and installs nothing")

        main = FakeMac("0.9.0", isMain: true, latest: "0.9.1"); companion = FakeMac("0.9.0", isMain: false, latest: "0.9.1"); pair(main, companion)
        main.work.waits = true; companion.work.waits = true
        companion.updater.install(); main.updater.install(); companion.updater.cancel(); run()
        check(untouched(main, companion), "Pressed on both and cancelled on one before the other's request arrives: both stop")

        // Only the companion is behind. Its user starts, and then the one at the main Mac does.
        main = FakeMac("0.9.1", isMain: true); companion = FakeMac("0.9.0", isMain: false); pair(main, companion)
        companion.work.waits = true; companion.updater.install(); main.updater.install(); run()
        check(!main.updater.isBusy && main.updater.problem.contains("already updating"), "A Mac updating by itself is left alone")
        companion.work.finish?(); wait { companion.quits == 1 }
        check(companion.quits == 1 && companion.work.installed == true && main.quits == 0, "and goes on")

        companion = FakeMac("0.9.0", isMain: false, latest: "0.9.1")
        companion.work.waits = true; companion.updater.resumesSession = { false }; companion.updater.install()
        companion.updater.resumesSession = { true }; companion.work.finish?(); wait { companion.quits == 1 }
        check(companion.work.installed == true, "A session which starts during the download is resumed too")

        main = FakeMac("0.9.0", isMain: true, latest: "0.9.1"); companion = FakeMac("0.9.0", isMain: false, installs: false); pair(main, companion)
        main.updater.install(); run()
        check(untouched(main, companion) && main.updater.problem.contains("Download"), "A copy which can't install says so before anything changes")
        check(companion.updater.canInstall == false, "An app built from source only points to the download")

        (main, companion) = macs()
        for message in [UpdateMessage(step: .install, version: "0.9.1"), .init(step: .ready, version: "0.9.1"), .init(step: .installing, version: "0.9.1"),
                        .init(step: .cancel, version: "0.9.1"), .init(step: .failed, version: "0.9.1")] { companion.updater.received(message) }
        run()
        check(untouched(companion) && companion.work.prepared == nil && companion.updater.problem.isEmpty, "Messages out of their place do nothing")
        check(companion.steps == [.failed], "An order to install what isn't ready here gets a refusal")
        companion.sent = []
        companion.updater.received(.init(step: .prepare, version: "../../0.9.1")); run()
        check(companion.work.prepared == nil && companion.sent.isEmpty, "A version which isn't one is ignored")
        companion.updater.received(.init(step: .prepare, version: "0.8.9")); companion.updater.received(.init(step: .prepare, version: "0.9.0")); run()
        check(companion.work.prepared == nil && companion.sent.allSatisfy { $0.problem == .notNewer }, "The other Mac can't ask for an older version")

        (main, companion) = macs()
        companion.work.waits = true; companion.updater.received(.init(step: .prepare, version: "0.9.1"))
        companion.updater.received(.init(step: .install, version: "0.9.1")); run()
        check(companion.work.installed == nil, "Told to install before it is ready: refused")
        companion.updater.received(.init(step: .prepare, version: "0.9.2")); run(0.05)
        check(companion.sent.last?.problem == .busy && companion.work.prepared == AppVersion("0.9.1"), "One update at a time")

        (main, companion) = macs()
        main.loses = .install; main.updater.install(); wait(3) { main.steps.contains(.failed) }; run()
        check(untouched(main, companion) && !main.updater.problem.isEmpty, "No answer after the order: both give up instead of waiting for ever")

        (main, companion) = macs()
        companion.loses = .installing; main.updater.install(); wait { main.quits == 1 && companion.quits == 1 }
        check(main.quits == 1 && companion.quits == 1, "The last answer is lost as the other Mac quits: this one follows it")
    }

    private static func answers(from server: String) {
        func latest(_ name: String) -> Result<AppVersion, UpdateProblem>? {
            let source = UpdateSource(repository: "\(server)/\(name)")
            var found: Result<AppVersion, UpdateProblem>?
            source.latest { found = $0 }
            wait { found != nil }
            return found
        }
        check((try? latest("good")?.get()) == AppVersion("1.1.0"), "The server's redirection names the latest version")
        check((try? latest("private")?.get()) == AppVersion("1.1.0"), "The request says nothing about the user, not even the language")
        for (name, text) in [("elsewhere", "to another address"), ("none", "to the list of releases"), ("page", "missing, with an ordinary page"), ("missing", "missing, with an error")] {
            check({ if case .failure(.offline)? = latest(name) { return true }; return false }(), "A redirection \(text) is not a version")
        }
        func download(_ name: String) -> (Result<Data, UpdateProblem>?, Double) {
            let source = UpdateSource(repository: "\(server)/\(name)")
            var found: Result<Data, UpdateProblem>?, part = 0.0
            source.download(AppVersion("1.1.0")!, progress: { part = $0 }) { found = $0.map { (try? Data(contentsOf: $0)) ?? Data() } }
            wait { found != nil }
            return (found, part)
        }
        let good = download("good")
        check((try? good.0?.get())?.count == 300_000 && good.1 == 1, "Downloads through a redirection, with its progress")
        check({ if case .failure(.offline)? = download("missing").0 { return true }; return false }(), "An error page is not a package")
        check({ if case .failure(.damaged)? = download("huge").0 { return true }; return false }(), "An absurd size is refused at once")
        check({ if case .failure(.offline)? = download("cut").0 { return true }; return false }(), "A download cut short is not a package")

        let defaults = MemoryDefaults()
        defaults.set(false, forKey: Updater.automaticKey)
        let updater = Updater(current: AppVersion("1.0.0"), source: UpdateSource(repository: "\(server)/good"), work: nil, defaults: defaults)
        updater.checkIfDue(); run(0.3)
        check(defaults.object(forKey: Updater.lastCheckKey) == nil && updater.stage == .idle, "Turned off: asks nothing")
        updater.checksAutomatically = true; wait { updater.offer != nil }
        check(updater.offer?.version == AppVersion("1.1.0") && defaults.string(forKey: Updater.latestKey) == "1.1.0", "Turned on: finds the new version")
        updater.checkIfDue(); check(updater.stage == .idle, "Not again on the same day")
        updater.checkIfDue(now: Date().addingTimeInterval(25 * 3_600)); check(updater.stage == .checking, "Again on the next day")
        wait { updater.stage == .idle }
        defaults.set(Date().addingTimeInterval(9_999_999), forKey: Updater.lastCheckKey)
        updater.checkIfDue(); check(updater.stage == .checking, "A date in the future doesn't stop the checks")
        wait { updater.stage == .idle }
        let offline = Updater(current: AppVersion("1.0.0"), source: UpdateSource(repository: "http://127.0.0.1:1"), work: nil, defaults: defaults)
        offline.check(quietly: true); wait { offline.stage == .idle }
        check(offline.problem.isEmpty, "Without internet, the daily check says nothing")
        offline.check(); wait { offline.stage == .idle }
        check(!offline.problem.isEmpty, "Without internet, Check Now says why")
    }
}
