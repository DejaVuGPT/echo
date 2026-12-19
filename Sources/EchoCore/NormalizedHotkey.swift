import Foundation

package enum HotkeyValidationError: LocalizedError, Equatable {
    case invalidKey(String)
    case missingModifiers
    case unknownModifier(String)

    package var errorDescription: String? {
        switch self {
        case .invalidKey(let key): return "无效的热键按键：\(key)"
        case .missingModifiers: return "热键至少需要一个修饰键"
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

    package init(_ config: HotkeyConfig) throws {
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
