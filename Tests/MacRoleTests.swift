import Foundation

func runMacRoleTests() {
    func role(_ values: [String: Any]) -> (MacRole?, UserDefaults) {
        let name = "DeskLink.MacRoleTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        for (key, value) in values { defaults.set(value, forKey: key) }
        MacRole.adoptEarlierChoice(in: defaults)
        return (MacRole(rawValue: defaults.string(forKey: MacRole.key) ?? ""), defaults)
    }
    check(role([:]).0 == nil, "A new installation has no role until the user chooses one")
    check(role(["desklinkRole": "Mac Studio — receptor"]).0 == .main, "The receiver of earlier versions is the main Mac")
    check(role(["desklinkRole": "MacBook — cliente"]).0 == .companion, "The client of earlier versions is the companion")
    check(role(["lastReceiverIdentity": "main-mac"]).0 == .companion, "A client which never touched the control keeps its role")
    check(role(["lastManualHost": "10.0.0.2"]).0 == .companion, "So does one which connected to an address")
    check(role(["lastManualHost": "", "useManualHost": true]).0 == nil, "An empty address is not a connection")
    check(role(["macRole": "companion", "desklinkRole": "Mac Studio — receptor"]).0 == .companion, "A new choice wins over the old one")
}
