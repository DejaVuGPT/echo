import AppKit
import ApplicationServices
import EchoCore
import Foundation

/// Lightweight frontmost app + focused window title reader.
/// Reuses existing Accessibility permission with a strict timeout and never scrapes page/editor bodies.
enum ActiveWindowContext {
    private static let axTimeoutSeconds: Float = 0.08

    /// Captures the frontmost app identity synchronously without blocking on Accessibility IPC.
    @MainActor
    static func currentFrontApp() -> (name: String?, pid: pid_t?) {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            return (nil, nil)
        }
        return (frontApp.localizedName, frontApp.processIdentifier)
    }

    /// Resolves `AppName - WindowTitle` off the main thread so sluggish foreground apps never delay mic startup.
    static func resolveLabel(appName: String?, pid: pid_t?) -> String? {
        guard let pid else {
            return PromptBuilder.formatActiveAppContext(appName: appName, windowTitle: nil)
        }
        let windowTitle = readFocusedWindowTitle(pid: pid)
        return PromptBuilder.formatActiveAppContext(appName: appName, windowTitle: windowTitle)
    }

    private static func readFocusedWindowTitle(pid: pid_t) -> String? {
        guard AXIsProcessTrusted() else {
            return nil
        }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, axTimeoutSeconds)

        guard let window = copyWindowElement(from: appElement, attribute: kAXFocusedWindowAttribute as CFString)
            ?? copyWindowElement(from: appElement, attribute: kAXMainWindowAttribute as CFString)
        else {
            return nil
        }

        AXUIElementSetMessagingTimeout(window, axTimeoutSeconds)
        var titleValue: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleValue)
        guard status == .success, let title = titleValue as? String else {
            return nil
        }
        return title
    }

    private static func copyWindowElement(from appElement: AXUIElement, attribute: CFString) -> AXUIElement? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(appElement, attribute, &value)
        guard status == .success, let value else { return nil }
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeBitCast(value, to: AXUIElement.self)
    }
}
