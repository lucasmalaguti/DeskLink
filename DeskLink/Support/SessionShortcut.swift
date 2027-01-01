import Carbon
import CoreGraphics
import Foundation

/// The idle/paused client shortcut. Dedicated input owns the same chord in
/// EventCapture instead; two handlers must never toggle the same session.
/// All methods and callbacks are main-thread owned.
final class SessionShortcut {
    var onAction: (() -> Void)?
    var onRegistrationChanged: ((OSStatus) -> Void)?
    private(set) var isRegistered = false
    private var enabled = false
    private var pressed = false
    private var pendingAction = false
    private var generation: UInt = 0
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var retry: DispatchWorkItem?
    private let isXDown: () -> Bool
    private static let identifier = EventHotKeyID(signature: 0x444C5348, id: 1) // DLSH

    init(isXDown: @escaping () -> Bool = {
        CGEventSource.keyState(.hidSystemState, key: CGKeyCode(kVK_ANSI_X))
    }) {
        self.isXDown = isXDown
    }

    func setEnabled(_ value: Bool) {
        precondition(Thread.isMainThread)
        guard enabled != value else { return }
        enabled = value
        generation &+= 1
        pressed = false
        pendingAction = false
        retry?.cancel()
        retry = nil
        if value {
            registerWhenReleased()
        } else {
            if let hotKey { UnregisterEventHotKey(hotKey) }
            hotKey = nil
            isRegistered = false
            onRegistrationChanged?(noErr)
        }
    }

    private func registerWhenReleased() {
        guard enabled else { return }
        // After the dedicated tap ends a session on key-down, X can still be
        // held. Wait before registering, or auto-repeat could reconnect it.
        if isXDown() {
            let expectedGeneration = generation
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.generation == expectedGeneration else { return }
                self.registerWhenReleased()
            }
            retry = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
            return
        }
        retry = nil
        if handler == nil {
            var eventTypes = [
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
            ]
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var identifier = EventHotKeyID()
                let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size,
                    nil, &identifier)
                guard status == noErr,
                      identifier.signature == SessionShortcut.identifier.signature,
                      identifier.id == SessionShortcut.identifier.id else {
                    return OSStatus(eventNotHandledErr)
                }
                let shortcut = Unmanaged<SessionShortcut>.fromOpaque(context).takeUnretainedValue()
                shortcut.handleHotKey(kind: GetEventKind(event))
                return noErr
            }, eventTypes.count, &eventTypes, Unmanaged.passUnretained(self).toOpaque(), &handler)
            guard status == noErr else {
                onRegistrationChanged?(status)
                return
            }
        }
        let status = RegisterEventHotKey(UInt32(kVK_ANSI_X), UInt32(cmdKey | optionKey | shiftKey),
            Self.identifier, GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &hotKey)
        isRegistered = status == noErr
        onRegistrationChanged?(status)
    }

    // Internal for deterministic tests: no synthetic keyboard input is needed.
    func handleHotKey(kind: UInt32) {
        guard enabled, isRegistered else { return }
        if kind == UInt32(kEventHotKeyPressed) {
            if !pendingAction { pressed = true }
        } else if kind == UInt32(kEventHotKeyReleased), pressed {
            pressed = false
            pendingAction = true
            let expectedGeneration = generation
            DispatchQueue.main.async { [weak self] in
                self?.actWhenReleased(generation: expectedGeneration)
            }
        }
    }

    private func actWhenReleased(generation expectedGeneration: UInt) {
        guard enabled, pendingAction, generation == expectedGeneration else { return }
        // A hotkey-release notification can arrive when a modifier is lifted
        // first. Never start capture while X itself can still auto-repeat.
        if isXDown() {
            let work = DispatchWorkItem { [weak self] in
                self?.actWhenReleased(generation: expectedGeneration)
            }
            retry = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
            return
        }
        retry = nil
        pendingAction = false
        onAction?()
    }

    func stop() {
        setEnabled(false)
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }

    deinit {
        retry?.cancel()
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
    }
}
