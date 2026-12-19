import Carbon
import EchoCore
import Foundation

/// Global hotkey manager backed by Carbon `RegisterEventHotKey`.
/// Cleanly intercepts Option+E (toggle) and temporary Escape (cancel during recording/polishing)
/// without requiring Input Monitoring permission.
final class HotkeyManager {
    private static let toggleHotKeyID: UInt32 = 1
    private static let cancelEscapeHotKeyID: UInt32 = 2
    private static let signature = OSType(0x4543484F) // 'ECHO'

    private var toggleHotKeyRef: EventHotKeyRef?
    private var cancelHotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private let onTrigger: () -> Void
    private var onCancelEscape: (() -> Void)?

    init(onTrigger: @escaping () -> Void) {
        self.onTrigger = onTrigger
    }

    @discardableResult
    func register(config: HotkeyConfig) -> Bool {
        unregisterToggle()
        guard ensureEventHandler() else { return false }

        guard let keyCode = Self.keyCode(for: config.key) else {
            return false
        }
        let modifiers = Self.carbonModifiers(for: config.modifiers)

        let hotKeyID = EventHotKeyID(signature: Self.signature, id: Self.toggleHotKeyID)
        let regStatus = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &toggleHotKeyRef
        )
        return regStatus == noErr
    }

    /// Temporarily binds `Esc` to cancel an active recording or polishing session.
    /// Always call `unregisterCancelEscape()` when returning to idle so normal apps keep `Esc`.
    @discardableResult
    func registerCancelEscape(onCancel: @escaping () -> Void) -> Bool {
        unregisterCancelEscape()
        self.onCancelEscape = onCancel
        guard ensureEventHandler() else { return false }

        let hotKeyID = EventHotKeyID(signature: Self.signature, id: Self.cancelEscapeHotKeyID)
        let regStatus = RegisterEventHotKey(
            UInt32(kVK_Escape),
            0,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &cancelHotKeyRef
        )
        return regStatus == noErr
    }

    func unregisterCancelEscape() {
        onCancelEscape = nil
        if let ref = cancelHotKeyRef {
            UnregisterEventHotKey(ref)
            cancelHotKeyRef = nil
        }
    }

    func unregister() {
        unregisterToggle()
        unregisterCancelEscape()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    private func unregisterToggle() {
        if let ref = toggleHotKeyRef {
            UnregisterEventHotKey(ref)
            toggleHotKeyRef = nil
        }
    }

    private func ensureEventHandler() -> Bool {
        if eventHandlerRef != nil { return true }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData in
                guard let userData, let eventRef else { return noErr }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard err == noErr else { return noErr }
                let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                if hotKeyID.id == HotkeyManager.toggleHotKeyID {
                    DispatchQueue.main.async {
                        manager.onTrigger()
                    }
                } else if hotKeyID.id == HotkeyManager.cancelEscapeHotKeyID, let cancel = manager.onCancelEscape {
                    // Capture this session's closure, not whichever one is registered at delivery time.
                    DispatchQueue.main.async { cancel() }
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )
        return status == noErr
    }

    deinit {
        unregister()
    }

    private static func carbonModifiers(for names: [String]) -> UInt32 {
        var mask: UInt32 = 0
        for raw in names {
            switch raw.lowercased() {
            case "option", "alt": mask |= UInt32(optionKey)
            case "command", "cmd": mask |= UInt32(cmdKey)
            case "control", "ctrl": mask |= UInt32(controlKey)
            case "shift": mask |= UInt32(shiftKey)
            default: break
            }
        }
        return mask == 0 ? UInt32(optionKey) : mask
    }

    private static func keyCode(for key: String) -> UInt32? {
        let map: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D,
            "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H,
            "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
            "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P,
            "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
            "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
            "space": kVK_Space, "return": kVK_Return, "tab": kVK_Tab
        ]
        return map[key.lowercased()].map { UInt32($0) }
    }
}
