import AppKit
import Carbon.HIToolbox

@MainActor public final class CarbonKeys {
    public init() {}
    private var keys: [UInt32: EventHotKeyRef] = [:]
    private var handler: EventHandlerRef?
    private static let signature: OSType = 0x44415354
    public var onPress: ((ShortcutIntent) -> Void)?
    public var onRelease: ((ShortcutIntent) -> Void)?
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
                if down {
                    if let intent = object.bank.press(keyID, down: true) { object.onPress?(intent) }
                } else if let intent = object.bank.release(keyID) {
                    object.onRelease?(intent)
                }
                return noErr
            }
        }
        return InstallEventHandler(GetApplicationEventTarget(), callback, 2, &events,
                                   Unmanaged.passUnretained(self).toOpaque(), &handler) == noErr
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
        if let registration = keys.removeValue(forKey: id) { UnregisterEventHotKey(registration) }
    }
    public func end() {
        bank.releaseAll()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }
}
