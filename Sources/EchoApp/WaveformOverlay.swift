import AppKit
import EchoCore
import SwiftUI

@MainActor
final class OverlayModel: ObservableObject {
    typealias Mode = OverlayMode

    static let barCount = 15
    private static let centerWeights: [CGFloat] = [
        0.26, 0.36, 0.48, 0.62, 0.76, 0.88, 0.96, 1.00,
        0.96, 0.88, 0.76, 0.62, 0.48, 0.36, 0.26
    ]

    @Published var mode: Mode = .hidden
    @Published var outputMode: OutputMode = .polish
    @Published var escapeRegistered = true
    @Published var elapsedText: String = "00:00"
    @Published var bars: [CGFloat] = Array(repeating: 0.0, count: OverlayModel.barCount)
    @Published var isReceivingVoice: Bool = false
    @Published var noAudioWarning: Bool = false
    @Published var audioWarning: String?
    @Published var livePreview: String = ""
    @Published var polishingStage: PipelineStage? = nil

    var onCancel: (() -> Void)?

    // Soft adaptive display-only metering state (never alters PCM sent to ASR)
    private var recentLevels: [CGFloat] = Array(repeating: 0, count: 8)
    private var smoothedLevel: CGFloat = 0
    private var noiseFloor: CGFloat = 0.04
    private var sessionPeak: CGFloat = 0.48
    private var phaseStep: Int = 0
    private var recordingStartedAt: Date?
    private var hadSpeech: Bool = false

    func resetForRecording() {
        recentLevels = Array(repeating: 0, count: 8)
        smoothedLevel = 0
        noiseFloor = 0.04
        sessionPeak = 0.48
        phaseStep = 0
        recordingStartedAt = Date()
        hadSpeech = false
        bars = Array(repeating: 0.0, count: Self.barCount)
        isReceivingVoice = false
        noAudioWarning = false
        livePreview = ""
        elapsedText = "00:00"
        polishingStage = nil
    }

    func pushLevel(_ raw: Float) {
        let level = CGFloat(max(0.0, min(1.0, raw)))

        // Track ambient noise floor gently downward or very slowly upward during quiet moments
        if level < noiseFloor {
            noiseFloor = noiseFloor * 0.85 + level * 0.15
        } else if level < noiseFloor + 0.08 {
            noiseFloor = noiseFloor * 0.992 + level * 0.008
        }

        let aboveFloor = max(0, level - noiseFloor * 0.85)

        // Adaptive peak envelope so both quiet and close mics get vivid dynamic range
        if aboveFloor > sessionPeak {
            sessionPeak = sessionPeak * 0.45 + aboveFloor * 0.55
        } else {
            sessionPeak = max(0.42, sessionPeak * 0.996)
        }

        let normalized = min(1.0, aboveFloor / max(0.35, sessionPeak))

        // Fast attack for snappy speech onset, smooth release for natural falloff
        let alpha: CGFloat = normalized > smoothedLevel ? 0.58 : 0.24
        smoothedLevel = smoothedLevel * (1 - alpha) + normalized * alpha

        recentLevels.removeFirst()
        recentLevels.append(smoothedLevel)
        phaseStep &+= 1

        let speakingNow = smoothedLevel > 0.10
        isReceivingVoice = speakingNow
        if speakingNow {
            hadSpeech = true
            if noAudioWarning {
                noAudioWarning = false
            }
        } else if !hadSpeech, let started = recordingStartedAt, Date().timeIntervalSince(started) >= 4.5 {
            if !noAudioWarning {
                noAudioWarning = true
            }
        }

        // Build center-symmetric live reactive bars with organic multi-band ripple
        let mid = Self.barCount / 2
        var nextBars = Array(repeating: CGFloat(0), count: Self.barCount)
        for i in 0..<Self.barCount {
            let dist = abs(i - mid)
            // Sample slightly delayed energy toward outer bars for a lively outward ripple
            let historyIdx = max(0, recentLevels.count - 1 - min(dist / 2, recentLevels.count - 1))
            let bandEnergy = recentLevels[historyIdx]
            let ripple = 0.86 + 0.14 * CGFloat(sin(Double(phaseStep) * 0.45 + Double(i) * 0.85))
            let heightNorm = min(1.0, bandEnergy * Self.centerWeights[i] * ripple)
            nextBars[i] = heightNorm < 0.03 ? 0 : heightNorm
        }
        bars = nextBars
    }
}

struct WaveformPillView: View {
    @ObservedObject var model: OverlayModel

    var body: some View {
        ZStack {
            switch model.mode {
            case .hidden:
                EmptyView()
            case .recording:
                recordingPill
            case .polishing:
                polishingPill
            case .toast(let message, let isError):
                toastPill(message: message, isError: isError)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private var recordingPill: some View {
        HStack(spacing: 7) {
            if model.outputMode == .translateToEnglish {
                Text("EN")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundColor(.black)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Capsule().fill(Color.white))
                    .fixedSize()
            }
            ZStack {
                if model.isReceivingVoice {
                    Circle()
                        .fill(Color.red.opacity(0.32))
                        .frame(width: 14, height: 14)
                }
                Circle()
                    .fill(model.isReceivingVoice ? Color.red : Color.red.opacity(0.65))
                    .frame(width: 8, height: 8)
            }
            .frame(width: 14, height: 14)
            .animation(.easeOut(duration: 0.12), value: model.isReceivingVoice)

            let compact = model.audioWarning != nil || model.noAudioWarning
            HStack(spacing: compact ? 1 : 2.5) {
                ForEach(0..<model.bars.count, id: \.self) { idx in
                    let val = model.bars[idx]
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Color.white.opacity(val > 0.05 ? (0.65 + 0.35 * Double(val)) : 0.36))
                        .frame(width: compact ? 1.8 : 2.8, height: max(3.2, 3.2 + val * 24.8))
                }
            }
            .frame(height: 28)
            .animation(.easeOut(duration: 0.075), value: model.bars)

            Text(model.elapsedText)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundColor(.white.opacity(0.9))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            if let warning = model.audioWarning {
                Text(warning).font(.system(size: 11)).foregroundColor(.yellow)
                    .lineLimit(2).minimumScaleFactor(0.85)
            } else if model.noAudioWarning {
                Label("未检测到声音", systemImage: "mic.slash.fill")
                    .font(.system(size: 11)).foregroundColor(.yellow).fixedSize()
                    .help("请检查麦克风")
            }

            cancelButton("取消本次录音")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(pillBackground)
    }

    private var polishingPill: some View {
        HStack(spacing: 9) {
            ProgressView()
                .controlSize(.small)
                .colorScheme(.dark)

            VStack(spacing: 2) {
                Text(model.polishingStage?.statusTitle ?? "收尾识别中…")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.92))
                    .lineLimit(1).minimumScaleFactor(0.8)
                if let warning = model.audioWarning {
                    Text(warning).font(.system(size: 11)).foregroundColor(.yellow)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
            }

            cancelButton(model.outputMode == .translateToEnglish ? "取消转写或翻译" : "取消转写或整理")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(pillBackground)
    }

    private func toastPill(message: String, isError: Bool) -> some View {
        HStack(spacing: 7) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 13))
                .foregroundColor(isError ? .yellow : .green)
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.white.opacity(0.92))
                .lineLimit(3)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 8)
        .background(pillBackground)
    }

    private func cancelButton(_ title: String) -> some View {
        Button(action: { model.onCancel?() }) {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 14))
                .foregroundColor(.white.opacity(0.65))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(title + (model.escapeRegistered ? " (Esc)" : ""))
    }

    private var pillBackground: some View {
        Capsule()
            .fill(Color.black.opacity(0.86))
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(0.15), lineWidth: 0.8)
            )
            .shadow(color: .black.opacity(0.38), radius: 12, y: 4)
    }
}

/// Non-activating floating capsule panel at bottom-center of screen; never steals focus from active apps.
@MainActor
final class WaveformOverlayController {
    let model = OverlayModel()
    private var panel: NSPanel?
    private var hideWorkItem: DispatchWorkItem?

    private static let panelWidth: CGFloat = 680
    private static let panelHeight: CGFloat = 78

    func showRecording(outputMode: OutputMode, escapeRegistered: Bool) {
        hideWorkItem?.cancel()
        model.outputMode = outputMode
        model.escapeRegistered = escapeRegistered
        model.resetForRecording()
        model.mode = .recording
        presentPanel()
    }

    func showPolishing(initialStage: PipelineStage, outputMode: OutputMode, escapeRegistered: Bool) {
        hideWorkItem?.cancel()
        model.outputMode = outputMode
        model.escapeRegistered = escapeRegistered
        model.polishingStage = initialStage
        model.mode = .polishing
        presentPanel()
    }

    func updatePolishingStage(_ stage: PipelineStage) {
        guard model.mode == .polishing else { return }
        model.polishingStage = model.polishingStage?.advancing(to: stage) ?? stage
    }

    func showToast(_ message: String, isError: Bool = false, duration: Double = 2.2, source: ToastSource = .session) {
        guard model.mode.allowsToast(from: source) else { return }
        hideWorkItem?.cancel()
        model.mode = .toast(message: message, isError: isError)
        presentPanel()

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

    private func presentPanel() {
        let panel = ensurePanel()
        let screen = screenWithMouse() ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)

        let width = min(Self.panelWidth, max(320, visible.width - 40))
        let height = Self.panelHeight
        let x = visible.midX - width / 2
        let y = visible.minY + 26
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
        panel.orderFrontRegardless()
    }

    private func ensurePanel() -> NSPanel {
        if let existing = panel {
            return existing
        }
        let hosting = NSHostingView(rootView: WaveformPillView(model: model))
        hosting.sizingOptions = []
        hosting.frame = NSRect(x: 0, y: 0, width: Self.panelWidth, height: Self.panelHeight)
        hosting.autoresizingMask = [.width, .height]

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
