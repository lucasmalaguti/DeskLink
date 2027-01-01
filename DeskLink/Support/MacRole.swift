import Foundation

/// What this Mac does in a session.
enum MacRole: String, CaseIterable, Identifiable {
    /// The Mac being used. It gains a display and receives the companion's input.
    case main
    /// Lends its display, keyboard, trackpad, microphone and camera to the main Mac.
    case companion

    static let key = "macRole"
    var id: String { rawValue }

    /// Nil until the user chooses: a new installation asks first.
    static func stored(in defaults: UserDefaults = .standard) -> MacRole? {
        if let role = MacRole(rawValue: defaults.string(forKey: key) ?? "") { return role }
        // Up to 0.6.21 the choice was stored as the label of its control, and only when it
        // was changed. A Mac which had already connected without one was the companion.
        if let label = defaults.string(forKey: "desklinkRole") { return label.hasSuffix("receptor") ? .main : .companion }
        let hasConnected = ["lastReceiverIdentity", "lastManualHost"].contains { defaults.string(forKey: $0)?.isEmpty == false }
        return hasConnected ? .companion : nil
    }

    /// The old key stays as it was, so an earlier version can still be opened.
    static func adoptEarlierChoice(in defaults: UserDefaults = .standard) {
        guard MacRole(rawValue: defaults.string(forKey: key) ?? "") == nil, let role = stored(in: defaults) else { return }
        defaults.set(role.rawValue, forKey: key)
    }
}
