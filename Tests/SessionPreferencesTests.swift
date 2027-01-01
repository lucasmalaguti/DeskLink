import AppKit
import Foundation

func runSessionPreferencesTests() {
    let suite = "DeskLink.PreferencesTest.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = ClientPreferences(defaults: defaults)
    check(preferences.quality == .balanced && !preferences.hasSavedReceiver, "First launch has safe defaults and no implicit receiver")
    preferences.rememberQuality(.quality, overWiFi: false)
    preferences.rememberReceiver(identity: "main-mac-identity", interfaceName: "bridge0", isWiFi: false)
    let reloaded = ClientPreferences(defaults: UserDefaults(suiteName: suite)!)
    check(reloaded.quality == .quality, "More quality survives a preferences reload")
    check(reloaded.matches(receiverIdentity: "main-mac-identity", interfaceName: "bridge0"), "Thunderbolt route survives a preferences reload")
    check(!reloaded.matches(receiverIdentity: "main-mac-identity", interfaceName: "en0"), "Wi-Fi discovery cannot silently replace the saved Thunderbolt route")
    check(!reloaded.matches(receiverIdentity: "another-main-mac", interfaceName: "bridge0"), "Saved route cannot select another main Mac")
    check(preferences.wifiWithoutCable && preferences.quality == .quality && preferences.wifiQuality == .wifi,
          "Without the cable, Wi-Fi is allowed and starts with its own profile")
    preferences.rememberQuality(.wifiMinimum, overWiFi: true)
    check(reloaded.quality == .quality && reloaded.wifiQuality == .wifiMinimum && reloaded.quality(overWiFi: true) == .wifiMinimum,
          "Adjusting Wi-Fi never changes the profile of the cable")
    preferences.rememberQuality(.responsive, overWiFi: true)
    check(reloaded.quality(overWiFi: true) == .responsive && reloaded.wifiQuality == .wifi,
          "A profile for the cable can be chosen for Wi-Fi, but is never used there by itself")
    preferences.rememberReceiver(identity: "main-mac-identity", interfaceName: "en0", isWiFi: true)
    check(reloaded.quality == .responsive, "A saved Wi-Fi route comes with the profile of Wi-Fi")
    preferences.rememberReceiver(identity: "main-mac-identity", interfaceName: "bridge0", isWiFi: false)
    check(reloaded.quality == .quality, "And the cable with its own")
    defaults.removeObject(forKey: ClientPreferences.wifiQualityKey)
    defaults.set("wifiLight", forKey: ClientPreferences.cableQualityKey)
    check(reloaded.quality(overWiFi: true) == .wifiLight, "The single choice of earlier versions still counts for Wi-Fi")
    preferences.rememberQuality(.quality, overWiFi: false)
    defaults.set(false, forKey: ClientPreferences.wifiWithoutCableKey)
    check(!reloaded.wifiWithoutCable, "The user can turn Wi-Fi in place of the cable off")

    // The main Mac may be announced without its identity, and its name saved instead.
    PairingStore.rememberName("Main Mac", of: "main-mac-identity", in: defaults)
    check(reloaded.matches(receiverIdentity: "Main Mac", interfaceName: "bridge0"), "A paired main Mac announced by name alone is recognised")
    preferences.rememberReceiver(identity: "Main Mac", interfaceName: "bridge0", isWiFi: false)
    check(reloaded.receiverIdentity == "main-mac-identity" && reloaded.matches(receiverIdentity: "main-mac-identity", interfaceName: "bridge0"),
          "A name saved by an earlier version finds the main Mac announced with its identity")
    check(!reloaded.matches(receiverIdentity: "main-mac-identity", interfaceName: "en0") && !reloaded.matches(receiverIdentity: "another-main-mac", interfaceName: "bridge0"),
          "Knowing the name changes neither the saved route nor the saved main Mac")
    preferences.rememberReceiver(identity: "Never paired", interfaceName: "bridge0", isWiFi: false)
    check(!reloaded.matches(receiverIdentity: "main-mac-identity", interfaceName: "bridge0"), "A name which never proved the pairing stands only for itself")
    preferences.rememberReceiver(identity: "main-mac-identity", interfaceName: "bridge0", isWiFi: false)
    defaults.set("unknown-future-value", forKey: "lastVideoQuality")
    check(preferences.quality == .balanced, "Unknown quality value has a safe fallback")
    defaults.set(true, forKey: "useManualHost")
    defaults.set("mainMac.local", forKey: "lastManualHost")
    check(reloaded.useManualHost && reloaded.manualHost == "mainMac.local", "Existing manual-host preferences remain compatible")

    check(preferences.wakeAddresses(for: "main-mac-identity").isEmpty, "No hardware address is assumed before the first session")
    preferences.rememberWakeAddresses(["02:00:00:00:00:02", "02:00:00:00:00:01"], for: "main-mac-identity")
    preferences.rememberWakeAddresses([], for: "main-mac-identity")
    check(reloaded.wakeAddresses(for: "main-mac-identity") == ["02:00:00:00:00:01", "02:00:00:00:00:02"]
          && reloaded.wakeAddresses(for: "another-main-mac").isEmpty,
          "Wake addresses survive a restart, belong to one main Mac and are not erased by an empty reply")

    defaults.set([WakeOnLAN.hiddenAddress], forKey: "wakeAddresses.old-studio")
    check(reloaded.wakeAddresses(for: "old-studio").isEmpty, "A masked address saved by 0.6.4 is ignored")

    check(!NetworkSupport.allowsPeerToPeer(defaults) && !NetworkSupport.tcpParameters().includePeerToPeer,
          "Direct Wi-Fi, which makes the normal Wi-Fi pause, is off unless chosen")
    defaults.set(true, forKey: NetworkSupport.peerToPeerKey)
    check(NetworkSupport.allowsPeerToPeer(defaults), "Direct Wi-Fi can be chosen for Macs without a common network")

    var state = PowerObservation()
    state.receive(.displaysSleep)
    check(state.state == .displaysAsleep, "Display sleep is distinct from system sleep")
    state.receive(.systemSleep)
    state.receive(.displaysSleep)
    check(state.state == .systemAsleep, "A late display-sleep event cannot downgrade system sleep")
    state.receive(.systemWake)
    check(state.state == .displaysAsleep, "Dark/network wake cannot prematurely wake the client display")
    state.receive(.displaysWake)
    check(state.state == .awake, "Display wake completes the system wake sequence")
    state.receive(.systemSleep)
    state.receive(.displaysWake)
    check(state.state == .systemAsleep, "Reordered display wake waits for system wake")
    state.receive(.systemWake)
    check(state.state == .awake, "Reordered notifications still converge to awake")

    // Inject a fake command. No pmset process or physical sleep is issued by tests.
    var requests = 0
    let power = SessionPower { done in requests += 1; done(true, "test stub") }
    func pump(_ duration: TimeInterval) { RunLoop.main.run(until: Date(timeIntervalSinceNow: duration)) }
    power.sleepClientDisplay()
    power.endSession()
    pump(0.25)
    check(requests == 0, "Disconnect cancels pending display-sleep command")
    power.sleepClientDisplay()
    power.keepClientAwake(display: true)
    pump(0.25)
    check(requests == 0, "Remote wake cancels pending display-sleep command")
    power.sleepClientDisplay()
    pump(0.25)
    check(requests == 1, "Sleep uses the injected one-shot command asynchronously")
    power.cancelDisplaySleep()
    pump(2.2)
    check(requests == 1, "Cancelled confirmation cannot re-sleep after wake")
    power.endSession()
    check(ownPowerAssertions().isEmpty, "Power cleanup releases every assertion after a sleep transition")

    let confirmingPower = SessionPower { done in
        requests += 1
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        done(true, "test stub")
    }
    confirmingPower.observe()
    confirmingPower.sleepClientDisplay()
    pump(2.5)
    check(requests == 2 && confirmingPower.state == .displaysAsleep,
          "Confirmed display sleep suppresses retries (notification simulated, hardware untouched)")
    confirmingPower.endSession()
}
