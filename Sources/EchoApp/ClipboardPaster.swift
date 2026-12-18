import AppKit
import ApplicationServices
import Foundation

enum PasteOutcome {
    case pasted
    case copiedOnlyNeedsAccessibility
}

/// Safely pastes text into the currently focused app by backing up and restoring NSPasteboard contents.
@MainActor
enum ClipboardPaster {
    static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func copyToClipboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    static func paste(_ text: String, restoreDelayMs: Int = 150) -> PasteOutcome {
        let pb = NSPasteboard.general
        let savedItems = snapshot(pb)

        pb.clearContents()
        pb.setString(text, forType: .string)
        let changeAfterWrite = pb.changeCount

        guard isAccessibilityTrusted(prompt: false) else {
            return .copiedOnlyNeedsAccessibility
        }

        sendCommandV()

        let delay = max(80, restoreDelayMs)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) {
            // Only restore if the user didn't copy something else in the meantime
            if pb.changeCount == changeAfterWrite {
                restore(savedItems, to: pb)
            }
        }
        return .pasted
    }

    private static func snapshot(_ pb: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        guard let items = pb.pasteboardItems else { return [] }
        return items.map { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict
        }
    }

    private static func restore(_ saved: [[NSPasteboard.PasteboardType: Data]], to pb: NSPasteboard) {
        pb.clearContents()
        guard !saved.isEmpty else { return }
        var restoredItems: [NSPasteboardItem] = []
        for entry in saved {
            let item = NSPasteboardItem()
            for (type, data) in entry {
                item.setData(data, forType: type)
            }
            restoredItems.append(item)
        }
        pb.writeObjects(restoredItems)
    }

    private static func sendCommandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let keyV: CGKeyCode = 0x09 // kVK_ANSI_V
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyV, keyDown: true)
        keyDown?.flags = .maskCommand
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyV, keyDown: false)
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }
}
