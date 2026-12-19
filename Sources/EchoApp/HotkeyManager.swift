import Carbon
import EchoCore
import Foundation

private extension NormalizedHotkey {
    var carbonKeyCode: UInt32 {
        switch key {
        case .a: return UInt32(kVK_ANSI_A)
        case .b: return UInt32(kVK_ANSI_B)
        case .c: return UInt32(kVK_ANSI_C)
        case .d: return UInt32(kVK_ANSI_D)
        case .e: return UInt32(kVK_ANSI_E)
        case .f: return UInt32(kVK_ANSI_F)
        case .g: return UInt32(kVK_ANSI_G)
        case .h: return UInt32(kVK_ANSI_H)
        case .i: return UInt32(kVK_ANSI_I)
        case .j: return UInt32(kVK_ANSI_J)
        case .k: return UInt32(kVK_ANSI_K)
        case .l: return UInt32(kVK_ANSI_L)
        case .m: return UInt32(kVK_ANSI_M)
        case .n: return UInt32(kVK_ANSI_N)
        case .o: return UInt32(kVK_ANSI_O)
        case .p: return UInt32(kVK_ANSI_P)
        case .q: return UInt32(kVK_ANSI_Q)
        case .r: return UInt32(kVK_ANSI_R)
        case .s: return UInt32(kVK_ANSI_S)
        case .t: return UInt32(kVK_ANSI_T)
        case .u: return UInt32(kVK_ANSI_U)
        case .v: return UInt32(kVK_ANSI_V)
        case .w: return UInt32(kVK_ANSI_W)
        case .x: return UInt32(kVK_ANSI_X)
        case .y: return UInt32(kVK_ANSI_Y)
        case .z: return UInt32(kVK_ANSI_Z)
        case .space: return UInt32(kVK_Space)
        case .return: return UInt32(kVK_Return)
        case .tab: return UInt32(kVK_Tab)
        }
    }

    var carbonModifiers: UInt32 {
        modifiers.reduce(into: UInt32(0)) { mask, modifier in
            switch modifier {
            case .control: mask |= UInt32(controlKey)
            case .option: mask |= UInt32(optionKey)
            case .shift: mask |= UInt32(shiftKey)
            case .command: mask |= UInt32(cmdKey)
            }
        }
    }
}

/// Carbon delivers application-target events on the main thread.
final class HotkeyManager {
    private static let signature = OSType(0x4543484F) // 'ECHO'

    // Each physical Carbon slot owns its ID pair for its lifetime. A role swap moves
    // the entire slot, so a later replacement never borrows the other live slot's ID.
    private final class Slot {
        var id: UInt32
        var ref: EventHotKeyRef?
        var hotkey: NormalizedHotkey?
        var generation: UInt64 = 0

        init(lastID: UInt32) { id = lastID }

        func matches(id: UInt32, generation: UInt64) -> Bool {
            ref != nil && self.id == id && self.generation == generation
        }

        func register(_ key: NormalizedHotkey) -> Bool {
            if hotkey == key { return true }
            let nextID = id <= 2 ? id + 2 : id - 2
            let eventID = EventHotKeyID(signature: HotkeyManager.signature, id: nextID)
            var candidate: EventHotKeyRef?
            let status = RegisterEventHotKey(
                key.carbonKeyCode, key.carbonModifiers, eventID, GetApplicationEventTarget(), 0, &candidate
            )
            guard status == noErr, let candidate else { return false }
            if let ref, UnregisterEventHotKey(ref) != noErr {
                UnregisterEventHotKey(candidate)
                return false
            }
            ref = candidate
            id = nextID
            hotkey = key
            generation += 1
            return true
        }

        @discardableResult
        func unregister() -> Bool {
            guard let old = ref else { return true }
            guard UnregisterEventHotKey(old) == noErr else { return false }
            ref = nil
            hotkey = nil
            generation += 1
            return true
        }
    }

    private var primary = Slot(lastID: 3)
    private var translate = Slot(lastID: 4)
    private var escapeID: UInt32 = 4
    private var cancelHotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private let onTrigger: (NormalizedHotkey) -> Void
    private var onCancelEscape: (() -> Void)?

    var active: HotkeyPair { (primary.hotkey, translate.hotkey) }

    init(onTrigger: @escaping (NormalizedHotkey) -> Void) {
        self.onTrigger = onTrigger
    }

    func apply(primary: NormalizedHotkey?, translate: NormalizedHotkey?) -> (primary: String?, translate: String?) {
        let previous = active
        let target: HotkeyPair = (primary, translate)
        var released: (slot: Slot, key: NormalizedHotkey)?
        changes: for change in HotkeyChange.plan(from: previous, to: target) {
            switch change {
            case .swapRoles:
                self.primary.generation += 1
                self.translate.generation += 1
                swap(&self.primary, &self.translate)
            case .unregister(let role):
                let slot = role == .polish ? self.primary : self.translate
                let destination = role == .polish ? translate : primary
                if let key = slot.hotkey, key == destination {
                    // A failed transfer must not leave the source vacant or give
                    // its old shortcut to the other role after replacement failed.
                    guard slot.unregister() else { break changes }
                    released = (slot, key)
                } else {
                    slot.unregister()
                }
            case .register(let role, let key):
                let slot = role == .polish ? self.primary : self.translate
                let peer = role == .polish ? self.translate : self.primary
                let registered = peer.hotkey != key && ensureEventHandler() && slot.register(key)
                if !registered, let released, released.slot.hotkey == nil,
                   self.primary.hotkey != released.key, self.translate.hotkey != released.key {
                    _ = released.slot.register(released.key)
                    break changes
                }
            }
        }

        func failure(_ name: String, _ requested: NormalizedHotkey?, _ actual: NormalizedHotkey?) -> String? {
            guard requested != actual else { return nil }
            guard let requested else { return "\(name)未能注销，仍使用 \(actual?.displayName ?? "")" }
            return "\(name) \(requested.displayName) 注册失败，可能被其他软件占用"
        }
        return (failure("主热键", primary, self.primary.hotkey), failure("翻译热键", translate, self.translate.hotkey))
    }

    @discardableResult
    func registerCancelEscape(onCancel: @escaping () -> Void) -> Bool {
        unregisterCancelEscape()
        guard cancelHotKeyRef == nil, ensureEventHandler() else { return false }
        escapeID = max(5, escapeID &+ 1)
        let id = EventHotKeyID(signature: Self.signature, id: escapeID)
        let status = RegisterEventHotKey(
            UInt32(kVK_Escape), 0, id, GetApplicationEventTarget(), 0, &cancelHotKeyRef
        )
        guard status == noErr, cancelHotKeyRef != nil else { return false }
        onCancelEscape = onCancel
        return true
    }

    func unregisterCancelEscape() {
        onCancelEscape = nil
        if let ref = cancelHotKeyRef, UnregisterEventHotKey(ref) == noErr {
            cancelHotKeyRef = nil
        }
    }

    func unregister() {
        primary.unregister()
        translate.unregister()
        unregisterCancelEscape()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    private func dispatch(_ id: UInt32) {
        if id == escapeID, let cancel = onCancelEscape {
            // Capture this session's closure, not whichever one is registered at delivery time.
            DispatchQueue.main.async { cancel() }
            return
        }
        let slot = id == primary.id ? primary : translate
        let generation = slot.generation
        guard slot.matches(id: id, generation: generation), let key = slot.hotkey else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.eventHandlerRef != nil, slot.matches(id: id, generation: generation) else { return }
            self.onTrigger(key)
        }
    }

    private func ensureEventHandler() -> Bool {
        if eventHandlerRef != nil { return true }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)
        )
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData in
                guard let userData, let eventRef else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    eventRef, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID
                )
                guard err == noErr, hotKeyID.signature == HotkeyManager.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                manager.dispatch(hotKeyID.id)
                return noErr
            },
            1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &eventHandlerRef
        )
        return status == noErr
    }

    deinit { unregister() }
}
