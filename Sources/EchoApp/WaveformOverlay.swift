import AppKit
import SwiftUI

@MainActor
final class OverlayModel: ObservableObject {
    enum Mode {
        case hidden
        case recording
        case polishing
        case toast(message: String, isError: Bool)
    }

    @Published var mode: Mode = .hidden
    @Published var elapsedText: String = "00:00"
    @Published var levels: [CGFloat] = Array(repeating: 0.12, count: 14)
    @Published var livePreview: String = ""

    var onCancel: (() -> Void)?

    func pushLevel(_ raw: Float) {
        let clamped = CGFloat(max(0.08, min(1.0, raw)))
        levels.removeFirst()
        levels.append(clamped)
    }

    func resetLevels() {
        levels = Array(repeating: 0.12, count: 14)
    }
}

struct WaveformPillView: View {
    @ObservedObject var model: OverlayModel

    var body: some View {
        Group {
            switch model.mode {
            case .hidden:
                EmptyView()
            case .recording:
                HStack(spacing: 10) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 8, height: 8)

                    HStack(spacing: 2.5) {
                        ForEach(0..<model.levels.count, id: \.self) { idx in
                            RoundedRectangle(cornerRadius: 1.5)
                                .fill(Color.white.opacity(0.92))
                                .frame(width: 2.5, height: max(4, model.levels[idx] * 22))
                        }
                    }
                    .frame(height: 24)

                    Text(model.elapsedText)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundColor(.white.opacity(0.9))

                    if !model.livePreview.isEmpty {
                        Text(tailPreview(model.livePreview))
                            .font(.system(size: 12))
                            .foregroundColor(.white.opacity(0.75))
                            .lineLimit(1)
                            .frame(maxWidth: 180, alignment: .leading)
                    }

                    Button(action: { model.onCancel?() }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(.white.opacity(0.55))
                    }
                    .buttonStyle(.plain)
                    .help("取消本次录音")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(pillBackground)
            case .polishing:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .colorScheme(.dark)
                    Text("正在整理文字…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white.opacity(0.92))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(pillBackground)
            case .toast(let message, let isError):
                HStack(spacing: 7) {
                    Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundColor(isError ? .yellow : .green)
                    Text(message)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white.opacity(0.92))
                        .lineLimit(1)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(pillBackground)
            }
        }
        .animation(.easeOut(duration: 0.12), value: model.levels)
    }

    private var pillBackground: some View {
        Capsule()
            .fill(Color.black.opacity(0.84))
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
            )
            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
    }

    private func tailPreview(_ text: String) -> String {
        let singleLine = text.replacingOccurrences(of: "\n", with: " ")
        if singleLine.count <= 18 { return singleLine }
        return "…" + String(singleLine.suffix(18))
    }
}

/// Non-activating floating capsule panel at bottom-center of screen; never steals focus from active apps.
@MainActor
final class WaveformOverlayController {
    let model = OverlayModel()
    private var panel: NSPanel?
    private var hideWorkItem: DispatchWorkItem?

    func showRecording() {
        hideWorkItem?.cancel()
        model.resetLevels()
        model.livePreview = ""
        model.elapsedText = "00:00"
        model.mode = .recording
        presentPanel(width: 440, height: 48)
    }

    func showPolishing() {
        hideWorkItem?.cancel()
        model.mode = .polishing
        presentPanel(width: 220, height: 44)
    }

    func showToast(_ message: String, isError: Bool = false, duration: Double = 2.2) {
        hideWorkItem?.cancel()
        model.mode = .toast(message: message, isError: isError)
        presentPanel(width: 340, height: 44)

        let item = DispatchWorkItem { [weak self] in
            self?.hide()
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: item)
    }

    func hide() {
        hideWorkItem?.cancel()
        model.mode = .hidden
        panel?.orderOut(nil)
    }

    private func presentPanel(width: CGFloat, height: CGFloat) {
        let panel = ensurePanel()
        let screen = screenWithMouse() ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)

        let x = visible.midX - width / 2
        let y = visible.minY + 38
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        panel.orderFrontRegardless()
    }

    private func ensurePanel() -> NSPanel {
        if let existing = panel {
            return existing
        }
        let hosting = NSHostingView(rootView: WaveformPillView(model: model))
        hosting.frame = NSRect(x: 0, y: 0, width: 440, height: 48)

        let newPanel = NSPanel(
            contentRect: hosting.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.level = .floating
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = false
        newPanel.hidesOnDeactivate = false
        newPanel.ignoresMouseEvents = false
        newPanel.isReleasedWhenClosed = false
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        newPanel.contentView = hosting

        self.panel = newPanel
        return newPanel
    }

    private func screenWithMouse() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
    }
}
