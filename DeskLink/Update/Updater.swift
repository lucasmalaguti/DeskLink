import Combine
import Foundation

/// Downloading and installing, apart from deciding when.
protocol UpdateWorking: AnyObject {
    /// Success means that the version is checked and only waits for `install`.
    func prepare(_ version: AppVersion, progress: @escaping (Double) -> Void,
                 completion: @escaping (Result<Void, UpdateProblem>) -> Void)
    /// After success this app must quit.
    func install(resuming: Bool, completion: @escaping (Result<Void, UpdateProblem>) -> Void)
    func cancel()
}

/// Says when there is a new version and, when the user asks, changes this Mac, the other one
/// or both. Two Macs change together: neither installs before both have the version checked.
/// Main queue.
final class Updater: ObservableObject {
    enum Stage: Equatable {
        case idle, checking, downloading(Double), waiting, installing
    }

    struct Offer: Equatable {
        let version: AppVersion
        let here: Bool
        let there: Bool
    }

    /// The other Mac in the current session, when its version can take part.
    struct Link {
        let version: AppVersion
        /// The other Mac is the main one: it leads if both users start at the same moment.
        let isMainMac: Bool
        let send: (UpdateMessage) -> Void
    }

    @Published private(set) var stage = Stage.idle
    /// What didn't work, and why.
    @Published private(set) var problemTitle = ""
    @Published private(set) var problem = ""
    /// The answer to "Check Now" when there is nothing new.
    @Published private(set) var isUpToDate = false
    @Published private var latest: AppVersion?
    @Published var checksAutomatically: Bool {
        didSet { defaults.set(checksAutomatically, forKey: Self.automaticKey); checkIfDue() }
    }

    static let automaticKey = "desklinkChecksForUpdates"
    static let lastCheckKey = "desklinkLastUpdateCheck"
    static let latestKey = "desklinkLatestVersion"
    static let interval: TimeInterval = 24 * 3_600

    let current: AppVersion?
    /// False when this copy can only point to the download. See UpdateInstaller.canReplace.
    let canInstall: Bool
    var link: () -> Link? = { nil }
    var resumesSession: () -> Bool = { false }
    var quit: () -> Void = {}

    private struct Attempt {
        let id = UUID()
        let version: AppVersion
        var leads: Bool
        let here: Bool
        let there: Bool
        /// The session, which installing ends, should come back.
        let resumes: Bool
        var readyHere = false
        var readyThere = false
        /// The leader has told the other Mac to install: it can't be called back.
        var ordered = false
        /// This Mac is installing.
        var installing = false
    }

    private var attempt: Attempt?
    private var deadline: DispatchWorkItem?
    private var timer: Timer?
    private let defaults: UserDefaults
    private let source: UpdateSource
    private let work: UpdateWorking?
    private let patience: TimeInterval
    /// A little longer than the helper waits for this app to quit: then nothing will replace it.
    private let quitPatience: TimeInterval
    private let farewell: TimeInterval

    init(current: AppVersion? = .current, source: UpdateSource = UpdateSource(), work: UpdateWorking?,
         defaults: UserDefaults = .standard, patience: TimeInterval = 45, quitPatience: TimeInterval = 70, farewell: TimeInterval = 0.5) {
        self.current = current
        self.source = source
        self.work = work
        self.defaults = defaults
        self.patience = patience
        self.quitPatience = quitPatience
        self.farewell = farewell
        canInstall = work != nil
        checksAutomatically = defaults.object(forKey: Self.automaticKey) as? Bool ?? true
        latest = defaults.string(forKey: Self.latestKey).flatMap(AppVersion.init)
        if let failed = defaults.string(forKey: UpdateHelper.failedKey).flatMap(AppVersion.init),
           let current, current < failed {
            report("DeskLink wasn't updated", "DeskLink \(failed) couldn't be installed on this Mac. You're still using the previous version.")
        }
    }

    // MARK: What there is to offer

    var offer: Offer? {
        guard let current else { return nil }
        let other = link()?.version
        let version = [latest, other].compactMap { $0 }.reduce(current, max)
        let here = version > current, there = other.map { $0 < version } ?? false
        return here || there ? Offer(version: version, here: here, there: there) : nil
    }

    var isBusy: Bool { attempt != nil }
    /// Once the other Mac has been told to install, stopping would leave two versions.
    var canCancel: Bool { attempt.map { !$0.ordered && !$0.installing } == true }

    func start() {
        // Not in the first seconds: opening the session comes first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.checkIfDue() }
        let timer = Timer(timeInterval: 3_600, repeats: true) { [weak self] _ in self?.checkIfDue() }
        timer.tolerance = 600
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func checkIfDue(now: Date = Date()) {
        guard checksAutomatically, attempt == nil, stage == .idle else { return }
        // A date in the future comes from a clock which was wrong.
        if let last = defaults.object(forKey: Self.lastCheckKey) as? Date, last <= now,
           now.timeIntervalSince(last) < Self.interval { return }
        check(quietly: true)
    }

    func check(quietly: Bool = false) {
        guard attempt == nil, stage == .idle, current != nil else { return }
        stage = .checking
        isUpToDate = false
        if !quietly { problem = "" }
        source.latest { [weak self] result in
            guard let self, self.stage == .checking else { return }
            self.stage = .idle
            switch result {
            case .success(let version):
                self.defaults.set(Date(), forKey: Self.lastCheckKey)
                self.defaults.set(version.description, forKey: Self.latestKey)
                if self.latest != version { DeskLinkLogger.shared.info("Update: the latest version is \(version).") }
                self.latest = version
                self.isUpToDate = self.offer == nil
            case .failure:
                if !quietly { self.report("DeskLink couldn't check for updates", "GitHub didn't answer. Check this Mac's internet connection and try again.") }
            }
        }
    }

    // MARK: Asked on this Mac

    func install() {
        guard attempt == nil, let offer, !offer.here || canInstall else { return }
        if stage == .checking { source.cancel(); stage = .idle }
        DeskLinkLogger.shared.info("Update to \(offer.version) requested: this Mac \(offer.here), the other \(offer.there).")
        begin(Attempt(version: offer.version, leads: true, here: offer.here, there: offer.there, resumes: resumesSession()))
        tell(.prepare)
    }

    func cancel() {
        guard canCancel else { return }
        tell(.cancel)
        end("")
    }

    func dismissProblem() { problem = "" }

    private func report(_ title: String, _ reason: String) {
        problemTitle = title
        problem = reason
    }

    private func begin(_ attempt: Attempt) {
        self.attempt = attempt
        problem = ""
        isUpToDate = false
        stage = .waiting
        wait(upTo: 1_200)
        guard attempt.here, let work else {
            self.attempt?.readyHere = true
            return
        }
        stage = .downloading(0)
        let version = attempt.version
        work.prepare(version, progress: { [weak self] part in
            guard let self, self.attempt?.version == version, case .downloading = self.stage else { return }
            self.stage = .downloading(min(max(part, 0), 1))
        }, completion: { [weak self] result in
            guard let self, self.attempt?.version == version else { return }
            if case .failure(let problem) = result {
                self.tell(.failed, problem)
                return self.end(problem.message(onOtherMac: false))
            }
            self.attempt?.readyHere = true
            self.stage = .waiting
            if self.attempt?.leads == false { self.tell(.ready) }
            self.proceed()
        })
    }

    /// The leader goes on once every Mac which changes is ready.
    private func proceed() {
        guard let attempt, attempt.leads, attempt.readyHere, attempt.readyThere || !attempt.there, !attempt.ordered else { return }
        guard attempt.there else { return installHere() }
        self.attempt?.ordered = true
        stage = .installing
        tell(.install)
        wait(upTo: patience)
    }

    private func installHere() {
        guard let attempt, !attempt.installing, let work else { return }
        self.attempt?.installing = true
        stage = .installing
        wait(upTo: patience)
        // The session may also have started after the click.
        work.install(resuming: attempt.resumes || resumesSession()) { [weak self] result in
            guard let self, self.attempt?.id == attempt.id else { return }
            if case .failure(let problem) = result {
                self.tell(.failed, problem)
                return self.end(problem.message(onOtherMac: false))
            }
            self.wait(upTo: self.quitPatience, otherwise: "DeskLink couldn't quit to install the update. Close any question it is asking and try again.")
            DeskLinkLogger.shared.info("Update: quitting to install \(attempt.version).")
            guard !attempt.leads else { return self.quit() }
            // The leader waits for this message before it quits too: let it leave first.
            self.tell(.installing)
            DispatchQueue.main.asyncAfter(deadline: .now() + self.farewell) {
                // If it failed there meanwhile, nobody would open this app again.
                if self.attempt?.id == attempt.id { self.quit() }
            }
        }
    }

    // MARK: Said by the other Mac

    func received(_ message: UpdateMessage) {
        guard let version = AppVersion(message.version), let link = link() else { return }
        if message.step == .prepare { return prepare(version, askedBy: link) }
        guard let attempt, attempt.version == version else {
            // Cancelled here as the other Mac decided to go on.
            if message.step == .install { refuse(version, .notInstalled, to: link) }
            return
        }
        switch message.step {
        case .ready where attempt.leads && attempt.there:
            self.attempt?.readyThere = true
            proceed()
        case .install where !attempt.leads && attempt.readyHere:
            installHere()
        case .installing where attempt.ordered:
            finishThere()
        case .failed:
            end((message.problem ?? .notInstalled).message(onOtherMac: true))
        case .cancel where canCancel:
            tell(.cancel) // It may have taken this Mac's own request for a new one.
            end("The update was cancelled on the other Mac.")
        default:
            break
        }
    }

    private func prepare(_ version: AppVersion, askedBy link: Link) {
        if let attempt {
            // An update of this Mac alone doesn't wait for anyone.
            guard attempt.leads, attempt.there, attempt.version == version, canCancel else { return refuse(version, .busy, to: link) }
            // Both users pressed the button: the main Mac leads, and the companion follows.
            guard link.isMainMac else { return }
            self.attempt?.leads = false
            if attempt.readyHere { tell(.ready) }
            return
        }
        guard let current, version > current else { return refuse(version, .notNewer, to: link) }
        guard canInstall else { return refuse(version, .notAllowed, to: link) }
        if stage == .checking { source.cancel(); stage = .idle }
        DeskLinkLogger.shared.info("Update to \(version) requested on the other Mac.")
        begin(Attempt(version: version, leads: false, here: true, there: true, resumes: resumesSession()))
    }

    /// The other Mac is changing version. Now this one, if it needs to.
    private func finishThere() {
        guard attempt?.here == true else { return end("") }
        installHere()
    }

    /// The session started or ended.
    func linkChanged() {
        objectWillChange.send()
        guard let attempt, attempt.there, !attempt.installing, link() == nil else { return }
        // Told to install and gone: that is what quitting looks like from here.
        if attempt.ordered { return finishThere() }
        end(UpdateProblem.otherMacLeft.message(onOtherMac: true))
    }

    /// To the other Mac, if it takes part in this attempt.
    private func tell(_ step: UpdateMessage.Step, _ problem: UpdateProblem? = nil) {
        guard let attempt, attempt.there else { return }
        link()?.send(UpdateMessage(step: step, version: attempt.version.description, problem: problem))
    }

    private func refuse(_ version: AppVersion, _ problem: UpdateProblem, to link: Link) {
        DeskLinkLogger.shared.warning("Update to \(version) requested on the other Mac: refused (\(problem.rawValue)).")
        link.send(UpdateMessage(step: .failed, version: version.description, problem: problem))
    }

    private func wait(upTo seconds: TimeInterval, otherwise reason: String? = nil) {
        deadline?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.attempt != nil else { return }
            self.tell(.failed, .tookTooLong)
            self.end(reason ?? UpdateProblem.tookTooLong.message(onOtherMac: false))
        }
        deadline = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func end(_ reason: String) {
        deadline?.cancel()
        attempt = nil
        work?.cancel()
        stage = .idle
        report("DeskLink wasn't updated", reason)
        if !reason.isEmpty { DeskLinkLogger.shared.warning("Update stopped: \(reason)") }
    }
}
