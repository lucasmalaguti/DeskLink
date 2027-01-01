import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit
import Network
import IOKit.pwr_mgt

var checks = 0
func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError("FAIL: \(message)") }
    checks += 1
    print("PASS: \(message)")
    fflush(stdout)
}

let screens = [CGRect(x: 0, y: 0, width: 1920, height: 1080),
               CGRect(x: -1440, y: 200, width: 1440, height: 900),
               CGRect(x: 1920, y: -400, width: 2048, height: 1280)]
for x in stride(from: -6000, through: 6000, by: 167) {
    for y in stride(from: -3000, through: 3000, by: 199) {
        let result = PointerBounds.constrain(CGPoint(x: x, y: y), to: screens)
        precondition(screens.contains { $0.contains(result) }, "Cursor escaped the actual display union")
    }
}
check(true, "Positions across negative origins, display gaps and outer boundaries stay on a screen")
check(PointerBounds.move(from: CGPoint(x: 1900, y: 1000), delta: CGPoint(x: 800, y: 0), screens: screens)
      == CGPoint(x: 1919, y: 1000), "Motion below an offset monitor stops at the edge instead of jumping upward")
let separated = [CGRect(x: 0, y: 0, width: 100, height: 100), CGRect(x: 200, y: 0, width: 100, height: 100)]
check(PointerBounds.move(from: CGPoint(x: 90, y: 50), delta: CGPoint(x: 150, y: 0), screens: separated)
      == CGPoint(x: 99, y: 50), "A large event cannot jump across a desktop gap")
check(PointerBounds.constrain(CGPoint(x: -300, y: 600), to: screens) == CGPoint(x: -300, y: 600), "Negative screen origin is preserved")
var drag = DragPointerState()
_ = drag.begin(at: CGPoint(x: 1900, y: 1000))
for _ in 0..<1000 {
    _ = drag.move(deltaX: 500, deltaY: 0, currentLocation: .zero, screens: [screens[0]])
}
check(drag.location == CGPoint(x: 1919, y: 1000), "Repeated out-of-bounds dragging does not accumulate invisible distance")
let movedBack = drag.move(deltaX: -3, deltaY: 0, currentLocation: .zero, screens: [screens[0]])
check(movedBack.x == 1916, "One small reverse movement immediately leaves the edge")
check(drag.end(at: .zero) == movedBack && drag.location == nil, "Three-finger release preserves the bounded endpoint")
_ = drag.begin(at: CGPoint(x: 1900, y: 300))
check(drag.move(deltaX: 60, deltaY: 0, currentLocation: .zero, screens: screens).x == 1960,
      "Drag crosses into an adjacent display")
let mouseUp = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
    mouseCursorPosition: CGPoint(x: -300, y: 600), mouseButton: .left)!
mouseUp.setIntegerValueField(.mouseEventDeltaX, value: 500)
let sanitized = RemoteMouseEventSanitizer.rebuild(mouseUp, source: nil)!
check(sanitized.location == mouseUp.location && sanitized.getIntegerValueField(.mouseEventDeltaX) == 0,
      "Release cannot apply residual companion movement a second time")

let packet = WakeOnLAN.packet(for: "01:23:45:67:89:ab")!
check(packet.count == 102 && packet.prefix(6) == Data(repeating: 255, count: 6), "Wake packet has a valid magic header and length")
check(packet.suffix(6) == Data([1, 0x23, 0x45, 0x67, 0x89, 0xab]), "Wake packet repeats the target hardware address")
check(WakeOnLAN.packet(for: "invalid") == nil, "Malformed wake address is rejected")
check(WakeOnLAN.packet(for: WakeOnLAN.hiddenAddress) == nil, "Address masked by macOS is never used as a wake target")
// Compare with this Mac's real hardware. Fixtures alone hid that apps were being
// given a placeholder: the system tool is the independent source of truth.
let ports = Process(), portsOutput = Pipe()
ports.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
ports.arguments = ["-listallhardwareports"]
ports.standardOutput = portsOutput
try! ports.run()
let portLines = String(decoding: portsOutput.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).components(separatedBy: "\n")
let primary = portLines.firstIndex(of: "Device: en0").map { portLines[$0 + 1].replacingOccurrences(of: "Ethernet Address: ", with: "").lowercased() }
check(primary != nil && WakeOnLAN.hardwareAddresses().contains(primary!),
      "The address sent to the companion is the real one of this Mac's main network port")

// Local pointer: hide requests stay balanced however often macOS makes us repeat them.
var pendingHides = 0, onScreen = true
let cursor = LocalCursor(hide: { pendingHides += 1; onScreen = false }, unhide: { pendingHides -= 1; onScreen = true },
                         isVisible: { onScreen })
check(!cursor.reappeared, "A cursor nobody asked to hide is not reported")
cursor.hide(); cursor.hide(); cursor.hide()
check(pendingHides == 1 && !cursor.reappeared, "Hiding again leaves exactly one pending request")
onScreen = true // macOS shows it without telling AppKit.
check(cursor.reappeared, "A cursor brought back by macOS is noticed")
cursor.hide()
check(!onScreen && pendingHides == 1, "Repeating the request hides it again")
cursor.show(); cursor.show()
check(pendingHides == 0 && onScreen && !cursor.reappeared, "Ending the session gives the cursor back once")

var drift = PointerDriftDetector()
let anchor = CGPoint(x: 1024, y: 665)
check((0..<50).allSatisfy { _ in !drift.isDrifting(at: anchor) }, "An anchored pointer is never reported")
check(!drift.isDrifting(at: CGPoint(x: 700, y: 400)) && (0..<5).allSatisfy { _ in !drift.isDrifting(at: CGPoint(x: 700, y: 400)) },
      "A single repositioning is not a loose pointer")
drift = PointerDriftDetector()
let track = (0..<4).map { drift.isDrifting(at: CGPoint(x: 1024 + Double($0) * 0.4, y: 665)) }
check(track == [false, false, false, true], "A slowly moving loose pointer is noticed within a few events")

var throttle = PointerRecoveryThrottle()
var attempts: [Int] = []
for second in 0..<200 where throttle.allows(now: Double(second)) { attempts.append(second) }
check(attempts.prefix(4) == [0, 1, 3, 7] && zip(attempts, attempts.dropFirst()).allSatisfy { $1 - $0 <= 30 }
      && attempts.count < 13, "Refused recovery is retried quickly at first, then at most every 30 s")
check(throttle.allows(now: 1000) && !throttle.allows(now: 1000.5) && throttle.allows(now: 1001.1),
      "A later problem is again handled at once")

// The app folder is renamed while open: macOS then refuses new screen captures.
let relocationRoot = FileManager.default.temporaryDirectory.appendingPathComponent("desklink-move-\(UUID().uuidString)")
let openedApp = relocationRoot.appendingPathComponent("DeskLink Teste.app"), renamedApp = relocationRoot.appendingPathComponent("DeskLink.app")
try! FileManager.default.createDirectory(at: openedApp, withIntermediateDirectories: true)
let relocation = AppRelocation(bundle: openedApp)
var relocations = 0
relocation.onChange = { relocations += 1 }
relocation.observe()
try! Data([1]).write(to: openedApp.appendingPathComponent("file"))
RunLoop.main.run(until: Date().addingTimeInterval(0.1))
check(!relocation.hasMoved && relocations == 0, "An app left in place is not reported")
try! FileManager.default.moveItem(at: openedApp, to: renamedApp)
RunLoop.main.run(until: Date().addingTimeInterval(0.2))
check(relocation.hasMoved && relocations == 1, "Renaming the open app is reported at once")
try! FileManager.default.createDirectory(at: openedApp, withIntermediateDirectories: true)
check(relocation.hasMoved, "Another copy at the old place does not hide the problem")
try! FileManager.default.removeItem(at: relocationRoot)
let declined = SCStreamError(.userDeclined), other = SCStreamError(.failedToStart)
check(ScreenCaptureFailure.message(for: declined, appMoved: true, otherwise: "X") == ScreenCaptureFailure.moved
      && ScreenCaptureFailure.message(for: declined, appMoved: false, otherwise: "X") == ScreenCaptureFailure.declined,
      "A refused capture says whether to reopen the app or to authorize it")
check(ScreenCaptureFailure.message(for: other, appMoved: true, otherwise: "X").hasPrefix("X: "),
      "Unrelated capture errors are not blamed on the rename")

let frame = WireFrame(kind: .powerState, payload: Data("systemAsleep".utf8)).encoded()
let decoder = FrameDecoder()
check(try! decoder.append(frame.prefix(3)).isEmpty, "Partial power message waits for the complete frame")
check(try! decoder.append(frame.dropFirst(3)).first?.kind == .powerState, "Power message survives TCP fragmentation")
let trustedKey = Data(repeating: 0xA7, count: 32)
let pinKey = PairingStore.key(for: "123456")

func ownPowerAssertions() -> [[String: Any]] {
    var result: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsByProcess(&result) == kIOReturnSuccess,
          let dict = result?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return [] }
    return dict[NSNumber(value: getpid())] ?? []
}
let power = SessionPower()
power.keepClientAwake(display: true)
check(ownPowerAssertions().count == 2, "Active client owns both system and display idle-sleep assertions")
power.keepClientAwake(display: true)
check(ownPowerAssertions().count == 2, "Repeated keep-awake does not leak power assertions")
power.keepClientAwake(display: false)
check(ownPowerAssertions().count == 1, "Main Mac display sleep releases only the client display assertion")
power.endSession()
check(ownPowerAssertions().isEmpty, "Disconnect releases all client keep-awake assertions")

func tlsProbe(identity: String, key: Data, expected: Bool, label: String) throws {
    let queue = DispatchQueue(label: "desklink.tests.tls.\(label)")
    let ready = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let listener = try NWListener(using: NetworkSupport.tcpParameters(keys: [("pairing", pinKey), ("trusted", trustedKey)]), on: .any)
    var accepted: [NWConnection] = []
    var success = false
    listener.stateUpdateHandler = { state in
        if case .ready = state { ready.signal() }
        if case .failed = state { ready.signal() }
    }
    listener.newConnectionHandler = { connection in
        accepted.append(connection)
        connection.stateUpdateHandler = { state in
            if case .failed = state, !expected { finished.signal() }
            if case .ready = state {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 128) { data, _, _, _ in
                    if data == Data("probe".utf8) {
                        connection.send(content: Data("ack".utf8), completion: .contentProcessed { _ in })
                    }
                }
            }
        }
        connection.start(queue: queue)
    }
    listener.start(queue: queue)
    guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port else {
        fatalError("TLS listener did not start: \(label)")
    }
    let client = NWConnection(host: "127.0.0.1", port: port,
        using: NetworkSupport.tcpParameters(keys: [(identity, key)]))
    client.stateUpdateHandler = { state in
        if case .ready = state {
            client.send(content: Data("probe".utf8), completion: .contentProcessed { error in
                if error != nil { finished.signal() }
            })
            client.receive(minimumIncompleteLength: 1, maximumLength: 128) { data, _, _, _ in
                success = data == Data("ack".utf8)
                finished.signal()
            }
        }
        if case .failed = state { finished.signal() }
    }
    client.start(queue: queue)
    let completed = finished.wait(timeout: .now() + 8) == .success
    queue.sync {
        print("TLS \(label): completed=\(completed), exchanged=\(success)")
        fflush(stdout)
        check(success == expected && (!expected || completed), label)
        client.cancel()
        accepted.forEach { $0.cancel() }
        listener.cancel()
    }
}

try tlsProbe(identity: "pairing", key: pinKey, expected: true, label: "First pairing establishes encrypted local transport")
try tlsProbe(identity: "trusted", key: trustedKey, expected: true, label: "Remembered key reconnects without a PIN")
try tlsProbe(identity: "pairing", key: PairingStore.key(for: "999999"), expected: false, label: "Wrong PIN cannot establish a session")
try tlsProbe(identity: "trusted", key: Data(repeating: 1, count: 32), expected: false, label: "Revoked key cannot establish a session")
runWakeIntentTests()
runLoginItemTests()
runScrollTests()
runMacRoleTests()
runVideoModelTests()
runClientPanelTests()
runSessionPreferencesTests()
print("All \(checks) checks passed. No physical input was injected and no physical display sleep was requested.")
