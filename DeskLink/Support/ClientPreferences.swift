import Foundation

/// Non-secret choices only. Pairing credentials remain in PairingStore/Keychain.
struct ClientPreferences {
    let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    static let cableQualityKey = "lastVideoQuality"
    static let wifiQualityKey = "lastWiFiQuality"
    /// One choice for the cable and another for Wi-Fi: what suits one is wrong for the other.
    func quality(overWiFi: Bool) -> VideoQualityProfile {
        let cable = VideoQualityProfile(rawValue: defaults.string(forKey: Self.cableQualityKey) ?? "")
        guard overWiFi else { return cable ?? .balanced }
        return VideoQualityProfile(rawValue: defaults.string(forKey: Self.wifiQualityKey) ?? "")
            ?? cable.flatMap { $0.isForWiFi ? $0 : nil } ?? .wifi // Before 0.6.21 there was a single choice.
    }
    /// For the saved route, which may not be listed now.
    var quality: VideoQualityProfile { quality(overWiFi: defaults.bool(forKey: "lastReceiverIsWiFi")) }
    static let sharpImageKey = "sharpImage"
    var sharpImage: Bool { defaults.bool(forKey: Self.sharpImageKey) }
    /// The name may have been saved in its place: see PairingStore.rememberName.
    var receiverIdentity: String {
        PairingStore.identity(for: defaults.string(forKey: "lastReceiverIdentity") ?? "", in: defaults)
    }
    var interfaceName: String { defaults.string(forKey: "lastReceiverInterface") ?? "auto" }
    var hasSavedReceiver: Bool { !receiverIdentity.isEmpty }
    /// Only for display, also while that Mac is asleep and not announced.
    static let receiverNameKey = "lastReceiverName"
    var receiverName: String? { defaults.string(forKey: Self.receiverNameKey) }
    var useManualHost: Bool { defaults.bool(forKey: "useManualHost") }
    var manualHost: String { defaults.string(forKey: "lastManualHost") ?? "" }

    func matches(receiverIdentity: String, interfaceName: String?) -> Bool {
        self.receiverIdentity == PairingStore.identity(for: receiverIdentity, in: defaults) && self.interfaceName == (interfaceName ?? "auto")
    }

    func rememberReceiver(identity: String, interfaceName: String?, isWiFi: Bool) {
        defaults.set(isWiFi, forKey: "lastReceiverIsWiFi")
        defaults.set(identity, forKey: "lastReceiverIdentity")
        defaults.set(interfaceName ?? "auto", forKey: "lastReceiverInterface")
    }

    /// Network hardware addresses, kept so a main Mac which is already asleep when
    /// the app opens can still be woken. Not credentials.
    func wakeAddresses(for alias: String) -> [String] {
        // 0.6.4 could store the masked placeholder instead of real addresses.
        (defaults.stringArray(forKey: "wakeAddresses.\(alias)") ?? []).filter { $0 != WakeOnLAN.hiddenAddress }
    }

    func rememberWakeAddresses(_ addresses: [String], for alias: String) {
        guard !addresses.isEmpty else { return }
        defaults.set(addresses.sorted(), forKey: "wakeAddresses.\(alias)")
    }

    static let wifiWithoutCableKey = "wifiWithoutCable"
    var wifiWithoutCable: Bool { defaults.object(forKey: Self.wifiWithoutCableKey) as? Bool ?? true }
    /// When DeskLink itself moves to Wi-Fi: the profiles for the cable ask too much of it.
    var wifiQuality: VideoQualityProfile {
        let chosen = quality(overWiFi: true)
        return chosen.isForWiFi ? chosen : .wifi
    }

    func rememberQuality(_ quality: VideoQualityProfile, overWiFi: Bool) {
        defaults.set(quality.rawValue, forKey: overWiFi ? Self.wifiQualityKey : Self.cableQualityKey)
    }
}
