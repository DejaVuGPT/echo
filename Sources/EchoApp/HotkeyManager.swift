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

/// Carbon consumes the physical shortcut without requiring Input Monitoring permission.
final class HotkeyManager {
    private static let signature = OSType(0x4543484F) // 'ECHO'
    private(set) var activeHotkey: NormalizedHotkey?
    private var toggleID: UInt32 = 3
    // Reserve 1 and 3 for toggle; each Esc registration gets its own Carbon event ID.
    private var escapeID: UInt32 = 4
    private var toggleHotKeyRef: EventHotKeyRef?
    private var cancelHotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private let onTrigger: () -> Void
    private var onCancelEscape: (() -> Void)?

    init(onTrigger: @escaping () -> Void) {
        self.onTrigger = onTrigger
    }

    func register(_ hotkey: NormalizedHotkey) -> Bool {
        if activeHotkey == hotkey { return true }
        guard ensureEventHandler() else { return false }

        let nextID: UInt32 = toggleID == 1 ? 3 : 1
        let id = EventHotKeyID(signature: Self.signature, id: nextID)
        var candidate: EventHotKeyRef?
        let status = RegisterEventHotKey(
            hotkey.carbonKeyCode, hotkey.carbonModifiers, id, GetApplicationEventTarget(), 0, &candidate
        )
        guard status == noErr, let candidate else { return false }
        if let old = toggleHotKeyRef, UnregisterEventHotKey(old) != noErr {
            UnregisterEventHotKey(candidate)
            return false
        }
        toggleHotKeyRef = candidate
        toggleID = nextID
        activeHotkey = hotkey
        return true
    }

    @discardableResult
    func registerCancelEscape(onCancel: @escaping () -> Void) -> Bool {
        unregisterCancelEscape()
        guard ensureEventHandler() else { return false }
        escapeID = max(4, escapeID &+ 1)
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
        if let ref = cancelHotKeyRef {
            UnregisterEventHotKey(ref)
            cancelHotKeyRef = nil
        }
    }

    func unregister() {
        if let ref = toggleHotKeyRef {
            UnregisterEventHotKey(ref)
            toggleHotKeyRef = nil
            activeHotkey = nil
        }
        unregisterCancelEscape()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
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
                let id = hotKeyID.id
                if id == manager.toggleID, manager.activeHotkey != nil {
                    DispatchQueue.main.async {
                        guard id == manager.toggleID, manager.activeHotkey != nil else { return }
                        manager.onTrigger()
                    }
                } else if id == manager.escapeID, let cancel = manager.onCancelEscape {
                    // Capture this session's closure, not whichever one is registered at delivery time.
                    DispatchQueue.main.async { cancel() }
                }
                return noErr
            },
            1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &eventHandlerRef
        )
        return status == noErr
    }

    deinit { unregister() }
}
