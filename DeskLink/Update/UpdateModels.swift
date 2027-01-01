import Foundation

/// Three numbers, as in the tag of every release. Anything else is not a version, so that
/// text from the network can't become part of an address or a path.
struct AppVersion: Comparable, CustomStringConvertible {
    private let parts: [Int]

    init?(_ text: String) {
        let pieces = text.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = pieces.compactMap { piece -> Int? in
            guard (1...4).contains(piece.count), piece.utf8.allSatisfy({ (48...57).contains($0) }),
                  piece.count == 1 || piece.first != "0" else { return nil }
            return Int(piece)
        }
        guard pieces.count == 3, numbers.count == 3 else { return nil }
        parts = numbers
    }

    var description: String { parts.map(String.init).joined(separator: ".") }
    static func < (left: Self, right: Self) -> Bool { left.parts.lexicographicallyPrecedes(right.parts) }

    static let current = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap(AppVersion.init)
}

/// Between two Macs in a session, so that both change version together. The other Mac only
/// names a version: each one downloads and checks its own copy.
struct UpdateMessage: Codable, Equatable {
    enum Step: String, Codable {
        /// "Download this version and check it, without installing."
        case prepare
        /// "Done: I can install whenever you say."
        case ready
        /// "We are both ready: install."
        case install
        /// "Installing now." The last message of this session.
        case installing
        case failed
        case cancel
    }
    let step: Step
    let version: String
    var problem: UpdateProblem? = nil
}

/// Sent to the other Mac too, which explains it in its own words.
enum UpdateProblem: String, Error, Codable {
    case offline, damaged, needsNewerSystem, notAllowed, busy, notNewer, keysLocked, otherMacLeft, tookTooLong, notInstalled

    /// An unknown reason comes from a later version.
    init(from decoder: Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .notInstalled
    }

    func message(onOtherMac: Bool) -> String {
        let here = onOtherMac ? "The other Mac" : "This Mac"
        switch self {
        case .offline: return "\(here) couldn't download the update. Check its internet connection and try again."
        case .damaged: return "The update was refused on \(onOtherMac ? "the other" : "this") Mac because it's damaged or not signed by the DeskLink project."
        case .needsNewerSystem: return "\(here) needs a newer version of macOS for this update."
        case .notAllowed: return "\(here) can't update DeskLink by itself. Download the new version and replace it there."
        case .busy: return "\(here) is already updating. Try again in a moment."
        case .notNewer: return "\(here) already has this version or a newer one."
        case .keysLocked: return "Keychain on \(onOtherMac ? "the other" : "this") Mac doesn't let DeskLink read its pairing. Quit DeskLink there, open it again, and choose Always Allow when macOS asks."
        case .tookTooLong: return "The update stopped because one of the Macs took too long. Nothing was changed."
        case .otherMacLeft: return "The update stopped because the other Mac disconnected. Nothing was changed."
        case .notInstalled: return "\(here) couldn't install the update. The previous version is still there."
        }
    }
}
