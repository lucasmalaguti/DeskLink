import Darwin
import Foundation
import ScreenCaptureKit

/// macOS validates privacy permissions against the place the app was opened from.
/// Renaming, moving or replacing it while it runs keeps the current capture alive
/// but makes every new one be refused, for instance after the main Mac sleeps.
final class AppRelocation {
    static let current = AppRelocation(bundle: Bundle.main.bundleURL)

    /// Called once, on the main queue.
    var onChange: (() -> Void)?

    private struct Identity: Equatable { let device: dev_t; let node: ino_t }
    private let path: String
    private let original: Identity?
    private var source: DispatchSourceFileSystemObject?

    init(bundle: URL) {
        path = bundle.path
        original = Self.identity(at: path)
    }

    deinit { source?.cancel() }

    var hasMoved: Bool { original != nil && Self.identity(at: path) != original }

    func observe() {
        guard source == nil else { return }
        let descriptor = open(path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.rename, .delete], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, self.hasMoved else { return }
            self.source?.cancel()
            self.onChange?()
            self.onChange = nil
        }
        source.setCancelHandler { close(descriptor) }
        self.source = source
        source.resume()
    }

    private static func identity(at path: String) -> Identity? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Identity(device: info.st_dev, node: info.st_ino)
    }
}

/// Says what to do about a refused capture instead of repeating the system's text.
enum ScreenCaptureFailure {
    static let moved = "DeskLink was renamed, moved, or replaced on the main Mac while it was open, so macOS refuses to capture the screen. Quit and reopen DeskLink there."
    static let declined = "macOS refused screen recording. On the main Mac, allow DeskLink in System Settings → Privacy & Security → Screen & System Audio Recording, then quit and reopen it."

    static func message(for error: Error, appMoved: Bool, otherwise: String) -> String {
        guard (error as? SCStreamError)?.code == .userDeclined else {
            return "\(otherwise): \(error.localizedDescription)"
        }
        return appMoved ? moved : declined
    }
}
