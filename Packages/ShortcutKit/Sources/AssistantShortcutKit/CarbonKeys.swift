import AppKit
import Carbon.HIToolbox

/// A registered hotkey event carries its binding ID, not a repeat bit.
/// While that opener is held, check only its primary key. Allow queued
/// Carbon/XPC releases to arrive. Elapsed time alone never ends a hold.
@MainActor public final class OpenerReleaseWatch {
    private var task: Task<Void, Never>?
    private var observedDown = false
    private var missing = 0
    private var lost: (() -> Void)?

    public init() {}

    public func start(_ chord: Chord, lost: @escaping () -> Void) {
        stop()
        guard chord.valid else { return }
        self.lost = lost
        let key = CGKeyCode(chord.code)
        task = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                sample(down: CGEventSource.keyState(.hidSystemState, key: key))
            }
        }
    }

    func sample(down: Bool) {
        guard let lost else { return }
        // An unavailable key-state source can look permanently released.
        // Trust an absence only after seeing this specific key held down.
        if down { observedDown = true }
        guard observedDown else { return }
        missing = down ? 0 : missing + 1
        guard missing == 3 else { return }
        stop()
        lost()
    }

    public func stop() {
        task?.cancel()
        task = nil
        lost = nil
        missing = 0
        observedDown = false
    }
}

@MainActor public final class CarbonKeys {
    public init() {}
    private var keys: [UInt32: EventHotKeyRef] = [:]
    private var handler: EventHandlerRef?
    private static let signature: OSType = 0x44415354
    public var onPress: ((ShortcutIntent) -> Void)?
    public var onRelease: ((ShortcutIntent) -> Void)?
    public var onOpenerLost: (() -> Void)?
    let releaseWatch = OpenerReleaseWatch()
    private var watchedID: UInt32?
    public lazy var bank = ShortcutBank(add: { [weak self] chord, id in self?.add(chord, id) ?? false },
                                 remove: { [weak self] id in self?.remove(id) })

    public func start() -> Bool {
        guard handler == nil else { return true }
        var events = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                      EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let callback: EventHandlerUPP = { _, event, ref in
            guard let event, let ref else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier) == noErr else {
                return OSStatus(eventNotHandledErr)
            }
            let keyID = identifier.id
            let signature = identifier.signature
            let down = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            return MainActor.assumeIsolated {
                guard signature == CarbonKeys.signature else { return OSStatus(eventNotHandledErr) }
                let object = Unmanaged<CarbonKeys>.fromOpaque(ref).takeUnretainedValue()
                object.deliver(keyID, down: down)
                return noErr
            }
        }
        return InstallEventHandler(GetApplicationEventTarget(), callback, 2, &events,
                                   Unmanaged.passUnretained(self).toOpaque(), &handler) == noErr
    }

    // Both the helper and the in-process registration pass through here.
    func deliver(_ id: UInt32, down: Bool) {
        if !down {
            if watchedID == id { stopWatching() }
            if let intent = bank.release(id) { onRelease?(intent) }
            return
        }
        guard let intent = bank.press(id, down: true) else { return }
        if intent == .reveal, let chord = bank.plan.open {
            watchedID = id
            releaseWatch.start(chord) { [weak self] in
                guard let self, watchedID == id else { return }
                watchedID = nil
                // Retire the bank latch. Never fabricate an up, even for XPC.
                if bank.release(id) == .reveal { onOpenerLost?() }
            }
        }
        onPress?(intent)
    }

    private func stopWatching() {
        releaseWatch.stop()
        watchedID = nil
    }

    private func add(_ chord: Chord, _ id: UInt32) -> Bool {
        guard start() else { return false }
        var systemKeys: Unmanaged<CFArray>?
        if CopySymbolicHotKeys(&systemKeys) == noErr,
           let list = systemKeys?.takeRetainedValue() as? [[String: Any]] {
            for item in list where item["kHISymbolicHotKeyEnabled"] as? Bool == true {
                guard let code = item["kHISymbolicHotKeyCode"] as? NSNumber,
                      let flags = item["kHISymbolicHotKeyModifiers"] as? NSNumber else { continue }
                if code.uint32Value == chord.code && flags.uint32Value & Chord.allowedFlags == chord.modifiers {
                    return false
                }
            }
        }
        var reference: EventHotKeyRef?
        let result = RegisterEventHotKey(chord.code, chord.modifiers, EventHotKeyID(signature: Self.signature, id: id),
                                         GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &reference)
        guard result == noErr, let reference else { return false }
        keys[id] = reference
        return true
    }

    private func remove(_ id: UInt32) {
        if watchedID == id { stopWatching() }
        if let registration = keys.removeValue(forKey: id) { UnregisterEventHotKey(registration) }
    }
    public func end() {
        stopWatching()
        bank.releaseAll()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }
}
