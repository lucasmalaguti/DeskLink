import AppKit
import Foundation
import os

final class DeskLinkLogger {
    static let shared = DeskLinkLogger()

    static let logURL: URL = {
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        return library
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("DeskLink", isDirectory: true)
            .appendingPathComponent("DeskLink.log", isDirectory: false)
    }()

    private let systemLogger = Logger(subsystem: "com.desklink.app", category: "DeskLink")
    private let queue = DispatchQueue(label: "com.desklink.file-logger", autoreleaseFrequency: .workItem)
    private let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// The new version, while it takes the place of the open one. See UpdateHelper.
    static var isHelper = false

    private init() {
        guard !Self.isHelper else { return }
        prepareLogFile()
        info("DeskLink started — version \(Self.appVersion)")
    }

    /// Before a process ends by itself: lines are written by another queue.
    func flush() { queue.sync {} }

    func info(_ message: String) {
        systemLogger.info("\(message, privacy: .public)")
        append(level: "INFO", message: message)
    }

    func warning(_ message: String) {
        systemLogger.warning("\(message, privacy: .public)")
        append(level: "WARN", message: message)
    }

    func error(_ message: String) {
        systemLogger.error("\(message, privacy: .public)")
        append(level: "ERROR", message: message)
    }

    static func revealLogFile() {
        shared.info("Showing the log file in Finder.")
        NSWorkspace.shared.activateFileViewerSelecting([logURL])
    }

    private func append(level: String, message: String) {
        queue.async {
            let timestamp = self.formatter.string(from: Date())
            let line = "\(timestamp) [\(level)] \(message)\n"
            guard let data = line.data(using: .utf8) else { return }
            do {
                let handle = try FileHandle(forWritingTo: Self.logURL)
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
                try handle.close()
            } catch {
                self.systemLogger.error("Could not write the log: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func prepareLogFile() {
        let manager = FileManager.default
        let directory = Self.logURL.deletingLastPathComponent()
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)

        if let attributes = try? manager.attributesOfItem(atPath: Self.logURL.path),
           let size = attributes[.size] as? NSNumber,
           size.intValue > 2 * 1_024 * 1_024 {
            let previous = directory.appendingPathComponent("DeskLink.previous.log")
            try? manager.removeItem(at: previous)
            try? manager.moveItem(at: Self.logURL, to: previous)
        }

        if !manager.fileExists(atPath: Self.logURL.path) {
            manager.createFile(atPath: Self.logURL.path, contents: nil)
        }
    }

    static var appVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return "\(version ?? "?") (\(build ?? "?"))"
    }
}
