import AppKit
import IOKit.pwr_mgt

/// System wake and display wake are distinct (including dark/network wake).
struct PowerObservation {
    enum Event { case displaysSleep, displaysWake, systemSleep, systemWake }
    private var displaysAsleep = false
    private var systemAsleep = false
    var state: RemotePowerState { systemAsleep ? .systemAsleep : (displaysAsleep ? .displaysAsleep : .awake) }

    mutating func receive(_ event: Event) {
        switch event {
        case .displaysSleep: displaysAsleep = true
        case .displaysWake: displaysAsleep = false
        case .systemSleep: systemAsleep = true; displaysAsleep = true
        case .systemWake: systemAsleep = false
        }
    }
}

/// All lifecycle operations run on the main queue. Explicit system sleep is never blocked.
final class SessionPower {
    var onChange: ((RemotePowerState) -> Void)?
    private var observation = PowerObservation()
    var state: RemotePowerState { observation.state }
    private var observers: [NSObjectProtocol] = []
    private var systemAssertion = IOPMAssertionID(0)
    private var displayAssertion = IOPMAssertionID(0)
    private var activityAssertion = IOPMAssertionID(0)
    private var lastActivity: TimeInterval = 0
    private var sleepGeneration = UUID()
    private var sleepWork: DispatchWorkItem?
    private var confirmationWork: DispatchWorkItem?
    private var wantsDisplaySleep = false
    private var displaySleepConfirmed = false
    private let requestDisplaySleep: (@escaping (Bool, String) -> Void) -> Void

    init(requestDisplaySleep: @escaping (@escaping (Bool, String) -> Void) -> Void = SessionPower.runDisplaySleepCommand) {
        self.requestDisplaySleep = requestDisplaySleep
    }

    func observe() {
        guard observers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        let events: [(Notification.Name, PowerObservation.Event)] = [
            (NSWorkspace.screensDidSleepNotification, .displaysSleep),
            (NSWorkspace.screensDidWakeNotification, .displaysWake),
            (NSWorkspace.willSleepNotification, .systemSleep),
            (NSWorkspace.didWakeNotification, .systemWake)
        ]
        for (name, event) in events {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                let oldState = self.state
                self.observation.receive(event)
                if name == NSWorkspace.screensDidSleepNotification, self.wantsDisplaySleep {
                    self.displaySleepConfirmed = true
                    self.confirmationWork?.cancel()
                    DeskLinkLogger.shared.info("macOS confirmed that this Mac's display is asleep.")
                }
                if oldState != self.state { self.onChange?(self.state) }
            })
        }
    }

    func keepClientAwake(display: Bool) {
        if display { cancelDisplaySleep() }
        if systemAssertion == 0 {
            create(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, id: &systemAssertion)
        }
        if display, displayAssertion == 0 {
            create(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString, id: &displayAssertion)
        } else if !display {
            release(&displayAssertion)
        }
    }

    func endSession() {
        cancelDisplaySleep()
        release(&activityAssertion)
        release(&displayAssertion)
        release(&systemAssertion)
    }

    func sleepClientDisplay() {
        cancelDisplaySleep()
        keepClientAwake(display: false)
        release(&activityAssertion)
        wantsDisplaySleep = true
        displaySleepConfirmed = state != .awake
        scheduleDisplaySleep(generation: sleepGeneration, attempt: 1)
    }

    func cancelDisplaySleep() {
        sleepGeneration = UUID()
        wantsDisplaySleep = false
        sleepWork?.cancel()
        confirmationWork?.cancel()
        sleepWork = nil
        confirmationWork = nil
    }

    private func scheduleDisplaySleep(generation: UUID, attempt: Int) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.sleepGeneration == generation, self.wantsDisplaySleep,
                  !self.displaySleepConfirmed else { return }
            DeskLinkLogger.shared.info("Asking the display to sleep (attempt \(attempt)).")
            self.requestDisplaySleep { [weak self] success, detail in
                DispatchQueue.main.async {
                    guard let self, self.sleepGeneration == generation, self.wantsDisplaySleep else { return }
                    if !success { DeskLinkLogger.shared.warning("The display sleep request failed: \(detail)") }
                }
            }
            let confirmation = DispatchWorkItem { [weak self] in
                guard let self, self.sleepGeneration == generation, self.wantsDisplaySleep,
                      !self.displaySleepConfirmed else { return }
                if attempt < 2 {
                    self.scheduleDisplaySleep(generation: generation, attempt: attempt + 1)
                } else {
                    DeskLinkLogger.shared.warning("macOS did not confirm that the display is asleep; it stays black. Another app may be keeping it awake.")
                }
            }
            self.confirmationWork = confirmation
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: confirmation)
        }
        sleepWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    private static func runDisplaySleepCommand(completion: @escaping (Bool, String) -> Void) {
        // Apple's pmset uses the current display manager path on Apple Silicon.
        // One-shot display sleep only: no sudo, persistent settings or brightness changes.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["displaysleepnow"]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        process.terminationHandler = { process in
            let detail = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            completion(process.terminationStatus == 0, "exit=\(process.terminationStatus) \(detail.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        do { try process.run() }
        catch { completion(false, error.localizedDescription) }
    }

    func userActivity(force: Bool = false) {
        cancelDisplaySleep()
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastActivity > 10 else { return }
        lastActivity = now
        let result = IOPMAssertionDeclareUserActivity("DeskLink: remote input" as CFString,
                                       kIOPMUserActiveLocal, &activityAssertion)
        if result != kIOReturnSuccess {
            release(&activityAssertion)
            DeskLinkLogger.shared.warning("Remote activity could not be declared: \(result).")
        }
    }

    private func create(_ type: CFString, id: inout IOPMAssertionID) {
        let result = IOPMAssertionCreateWithName(type, IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "DeskLink: remote session active" as CFString, &id)
        if result != kIOReturnSuccess {
            id = 0
            DeskLinkLogger.shared.warning("This Mac could not be kept awake: \(result).")
        }
    }
    private func release(_ id: inout IOPMAssertionID) {
        guard id != 0 else { return }
        IOPMAssertionRelease(id)
        id = 0
    }
    deinit {
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        endSession()
    }
}
