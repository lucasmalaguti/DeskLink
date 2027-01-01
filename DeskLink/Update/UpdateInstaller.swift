import Foundation

/// One line each way, as JSON, between the version which leaves and the one which arrives.
/// Versions years apart may meet here: fields can be added, never changed or removed.
struct UpdateOrder: Codable {
    /// First line: what to replace.
    var target: String? = nil
    /// Second line: install. The name of the KeyOffer, if there are keys.
    var keys: String? = nil
    var resumes: Bool? = nil
    /// At any moment before the app quits: leave everything as it was.
    var cancels: Bool? = nil
}

enum UpdateAnswer: String {
    case ready, quit
}

/// In the running version. Downloads and checks the next one, then starts it as a helper
/// which replaces this app once it has quit. Main queue, except where said.
final class UpdateInstaller: UpdateWorking {
    static let packageName = "DeskLink.zip"
    private let target: URL
    private let requirement: String
    private let current: AppVersion
    private let source: UpdateSource
    private let keys: () -> [String: Data]?
    private let queue = DispatchQueue(label: "com.desklink.update", qos: .userInitiated)
    private(set) var folder: URL?
    /// The new version, started as `UpdateHelper`.
    private var helper: GenuineProcess?
    /// Changes when an attempt is abandoned, so that its late results are ignored.
    private var attempt = UUID()

    init(target: URL = Bundle.main.bundleURL, current: AppVersion, source: UpdateSource = UpdateSource(),
         signedBy requirement: String = UpdatePackage.project, keys: @escaping () -> [String: Data]?) {
        self.target = target
        self.current = current
        self.source = source
        self.requirement = requirement
        self.keys = keys
    }

    /// False for an app built from source, in a folder of another user, or opened by macOS
    /// from a temporary place because it was never moved to Applications. Also for a previous
    /// version which could not return to its place.
    static func canReplace(_ target: URL = Bundle.main.bundleURL, signedBy requirement: String = UpdatePackage.project) -> Bool {
        let files = FileManager.default
        return !target.path.contains("/AppTranslocation/") && target != UpdateHelper.place(beside: target)
            && files.isWritableFile(atPath: target.deletingLastPathComponent().path) && files.isWritableFile(atPath: target.path)
            && (try? UpdatePackage.check(target, signedBy: requirement)) != nil
    }

    /// For this copy of DeskLink, which may be able only to point to the download.
    static func forThisApp() -> Updater {
        guard let current = AppVersion.current, canReplace() else { return Updater(work: nil) }
        return Updater(current: current, work: UpdateInstaller(current: current, keys: {
            PairingStore.allKeys(isMainMac: MacRole.stored(in: .standard) == .main)
        }))
    }

    func prepare(_ version: AppVersion, progress: @escaping (Double) -> Void,
                 completion: @escaping (Result<Void, UpdateProblem>) -> Void) {
        cancel()
        guard keys() != nil else { return completion(.failure(.keysLocked)) }
        let id = attempt
        source.download(version, progress: progress) { [weak self] result in
            guard let self, self.attempt == id else { return }
            do {
                // On the same disk as the app, in a folder which macOS empties by itself.
                let folder = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                         appropriateFor: self.target, create: true)
                self.folder = folder
                let package = folder.appendingPathComponent(Self.packageName)
                try FileManager.default.moveItem(at: try result.get(), to: package)
                self.queue.async { [target = self.target, requirement = self.requirement, current = self.current] in
                    let prepared = Result { () throws -> GenuineProcess in
                        let contents = folder.appendingPathComponent("app", isDirectory: true)
                        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: false)
                        let app = try UpdatePackage.unpack(package, in: contents)
                        // A genuine but older app is not an update, whatever its address said.
                        guard try UpdatePackage.check(app, signedBy: requirement) == version, version > current else {
                            throw UpdateProblem.damaged
                        }
                        return try Self.start(app, replacing: target, signedBy: requirement)
                    }.mapError { $0 as? UpdateProblem ?? .notInstalled }
                    DispatchQueue.main.async {
                        guard self.attempt == id else {
                            if case .success(let helper) = prepared { Self.stop(helper) }
                            try? FileManager.default.removeItem(at: folder)
                            return
                        }
                        if case .success(let helper) = prepared {
                            self.helper = helper
                            DeskLinkLogger.shared.info("Update: DeskLink \(version) downloaded, checked and ready.")
                        }
                        completion(prepared.map { _ in })
                    }
                }
            } catch {
                completion(.failure(error as? UpdateProblem ?? .notInstalled))
            }
        }
    }

    /// After success this app must quit: the helper is waiting for it.
    func install(resuming: Bool, completion: @escaping (Result<Void, UpdateProblem>) -> Void) {
        guard let helper else { return completion(.failure(.notInstalled)) }
        guard let keys = keys() else { return completion(.failure(.keysLocked)) }
        let id = attempt
        queue.async { [weak self, requirement] in
            let accepted = Self.order(helper, giving: keys, resuming: resuming, signedBy: requirement)
            DispatchQueue.main.async {
                guard self?.attempt == id else { return }
                completion(accepted ? .success(()) : .failure(.notInstalled))
            }
        }
    }

    func cancel() {
        attempt = UUID()
        source.cancel()
        helper.map(Self.stop)
        helper = nil
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
    }
    private static func start(_ app: URL, replacing target: URL, signedBy requirement: String) throws -> GenuineProcess {
        guard let executable = Bundle(url: app)?.executableURL,
              let helper = GenuineProcess(executable, [UpdateHelper.argument, UpdateHelper.Mode.install.rawValue], signedBy: requirement)
        else { throw UpdateProblem.damaged }
        guard helper.send(UpdateOrder(target: target.path)), helper.answer(within: 60) == .ready else {
            stop(helper)
            throw UpdateProblem.notInstalled
        }
        return helper
    }

    private static func order(_ helper: GenuineProcess, giving keys: [String: Data], resuming: Bool, signedBy requirement: String) -> Bool {
        var offer: KeyOffer?
        if !keys.isEmpty {
            offer = KeyOffer(keys, signedBy: requirement)
            guard offer != nil else { return false }
        }
        guard helper.send(UpdateOrder(keys: offer?.name, resumes: resuming)) else { return false }
        if let offer, !offer.serve() { return false }
        return helper.answer(within: 20) == .quit
    }

    /// It removes what it prepared and ends.
    private static func stop(_ helper: GenuineProcess) {
        _ = helper.send(UpdateOrder(cancels: true))
        DispatchQueue.global().async { helper.finish(within: 15) }
    }
}
