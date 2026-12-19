import Foundation

package enum HotkeyValidationError: LocalizedError, Equatable {
    case invalidKey(String)
    case missingModifiers
    case unknownModifier(String)
    case translationConflict

    package var errorDescription: String? {
        switch self {
        case .invalidKey(let key): return "无效的热键按键：\(key)"
        case .missingModifiers: return "热键至少需要一个修饰键"
        case .translationConflict: return "翻译热键与主热键相同，已暂不启用翻译热键"
        case .unknownModifier(let name): return "未知热键修饰键：\(name)"
        }
    }
}

/// Canonical names are independent of platform-specific virtual key codes and bit masks.
package struct NormalizedHotkey: Equatable, Sendable {
    package enum Key: String, Sendable {
        case a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q, r, s, t, u, v, w, x, y, z
        case space, `return`, tab
    }

    package enum Modifier: String, CaseIterable, Sendable {
        case control, option, shift, command
    }

    package let key: Key
    package let modifiers: Set<Modifier>

    package init(_ config: HotkeyConfig) throws(HotkeyValidationError) {
        guard let key = Key(rawValue: config.key.lowercased()) else {
            throw HotkeyValidationError.invalidKey(config.key)
        }
        guard !config.modifiers.isEmpty else { throw HotkeyValidationError.missingModifiers }
        var modifiers = Set<Modifier>()
        for name in config.modifiers {
            switch name.lowercased() {
            case "option", "alt": modifiers.insert(.option)
            case "command", "cmd": modifiers.insert(.command)
            case "control", "ctrl": modifiers.insert(.control)
            case "shift": modifiers.insert(.shift)
            default: throw HotkeyValidationError.unknownModifier(name)
            }
        }
        self.key = key
        self.modifiers = modifiers
    }

    package var displayName: String {
        var names = Modifier.allCases.filter(modifiers.contains).map { $0.rawValue.capitalized }
        names.append(key.rawValue.capitalized)
        return names.joined(separator: "+")
    }
}

package typealias HotkeyPair = (primary: NormalizedHotkey?, translate: NormalizedHotkey?)

/// Resolve the physical event against registrations that survived this press's config reload.
package func resolveHotkeyOutputMode(
    for key: NormalizedHotkey, in active: HotkeyPair, defaultOutputMode: OutputMode
) -> OutputMode? {
    if key == active.primary { return defaultOutputMode }
    if key == active.translate { return .translateToEnglish }
    return nil
}

package struct ValidatedHotkeys: Sendable {
    package let target: HotkeyPair
    package let primaryError: HotkeyValidationError?
    package let translateError: HotkeyValidationError?

    package init(_ config: EchoConfig) {
        func validate(_ config: HotkeyConfig?) -> (NormalizedHotkey?, HotkeyValidationError?) {
            guard let config else { return (nil, nil) }
            do throws(HotkeyValidationError) { return (try NormalizedHotkey(config), nil) }
            catch { return (nil, error) }
        }

        let (primary, primaryError) = validate(config.hotkey)
        let (translate, translateError) = validate(config.translateHotkey)
        let conflict = primary != nil && primary == translate
        self.target = (primary, conflict ? nil : translate)
        self.primaryError = primaryError
        self.translateError = conflict ? .translationConflict : translateError
    }
}

package enum HotkeyChange: Equatable, Sendable {
    /// Replace the role's old registration only after the new one succeeds.
    case register(OutputMode, NormalizedHotkey)
    case unregister(OutputMode)
    case swapRoles

    package static func plan(from current: HotkeyPair, to target: HotkeyPair) -> [HotkeyChange] {
        let primary = target.primary
        let translate = target.translate == primary ? nil : target.translate
        let takesTranslation = primary != nil && primary == current.translate
        let takesPrimary = translate != nil && translate == current.primary
        if takesTranslation && takesPrimary { return [.swapRoles] }

        // Free a transferred combination before its new owner tries to register it.
        var actions: [HotkeyChange] = []
        if takesTranslation { actions.append(.unregister(.translateToEnglish)) }
        if takesPrimary { actions.append(.unregister(.polish)) }

        func update(_ role: OutputMode, from old: NormalizedHotkey?, to new: NormalizedHotkey?) {
            guard old != new else { return }
            if let new {
                actions.append(.register(role, new))
            } else {
                actions.append(.unregister(role))
            }
        }
        update(.polish, from: takesPrimary ? nil : current.primary, to: primary)
        update(.translateToEnglish, from: takesTranslation ? nil : current.translate, to: translate)
        return actions
    }
}
