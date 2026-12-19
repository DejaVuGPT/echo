import AppKit
import EchoCore
import Foundation
import ServiceManagement

@MainActor
final class EchoAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum AppState {
        case idle
        case recording(startedAt: Date)
        case polishing
    }

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let overlay = WaveformOverlayController()
    private let audioCapture = AudioCapture()
    private let audioMuteController = AudioMuteController()
    private var hotkeyManager: HotkeyManager?

    private var config: EchoConfig = EchoConfig()
    private let historyStore = HistoryStore()
    private var pipeline: RecordingPipeline?
    private var polishingTask: Task<Void, Never>?
    private var state: AppState = .idle
    private var elapsedTimer: Timer?
    private var lastErrorText: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        reloadConfig()
        setupStatusItem()
        setupHotkey()

        overlay.model.onCancel = { [weak self] in
            self?.cancelActiveSession()
        }

        if !ClipboardPaster.isAccessibilityTrusted(prompt: false) {
            overlay.showToast("Echo 已启动（请在系统设置授予辅助功能以自动粘贴）", isError: false, duration: 3.5)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        polishingTask?.cancel()
        hotkeyManager?.unregister()
        audioCapture.stop()
        audioMuteController.restoreIfNeeded()
    }

    @discardableResult
    private func reloadConfig() -> Bool {
        do {
            config = try ConfigLoader.load()
            historyStore.updateRetention(
                limit: config.historyLimit,
                keepRecordings: config.keepAudioRecordings
            )
            ensureDefaultVocabFile()
            return true
        } catch {
            lastErrorText = "读取配置失败：\(error.localizedDescription)"
            return false
        }
    }

    private func ensureDefaultVocabFile() {
        let url = config.resolvedVocabURL
        if !FileManager.default.fileExists(atPath: url.path) {
            let starter = """
            # Echo 个人词表（每行一个词条，支持 错词 -> 正确词）
            Echo
            WandaBot
            Paseo
            DeepSeek
            Qwen3-ASR
            """
            try? starter.data(using: .utf8)?.write(to: url, options: .atomic)
        }
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        statusItem.menu = menu
        updateStatusBarAppearance()
    }

    private func setupHotkey() {
        hotkeyManager = HotkeyManager { [weak self] in
            Task { @MainActor in
                self?.toggleRecording()
            }
        }
        let ok = hotkeyManager?.register(config: config.hotkey) ?? false
        if !ok {
            lastErrorText = "热键 \(hotkeyDisplayName()) 注册失败，可能被其他软件占用"
        }
    }

    private func hotkeyDisplayName() -> String {
        let mods = config.hotkey.modifiers.map { $0.capitalized }.joined(separator: "+")
        return "\(mods)+\(config.hotkey.key.uppercased())"
    }

    private func updateStatusBarAppearance() {
        guard let button = statusItem.button else { return }
        switch state {
        case .idle:
            let symbol = lastErrorText == nil ? "waveform" : "exclamationmark.triangle"
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Echo")
            button.title = ""
        case .recording(let startedAt):
            button.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "正在录音")
            button.title = " " + formatElapsed(Date().timeIntervalSince(startedAt))
        case .polishing:
            button.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: "正在整理")
            button.title = ""
        }
    }

    private func formatElapsed(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    // MARK: - Recording Lifecycle

    @objc private func toggleRecording() {
        switch state {
        case .idle:
            startRecording()
        case .recording:
            stopAndPolish()
        case .polishing:
            overlay.showToast("正在整理上一条语音，请稍候", isError: false, duration: 1.5)
        }
    }

    private func startRecording() {
        reloadConfig()
        lastErrorText = nil

        if config.asr.resolvedAPIKey().isEmpty {
            let msg = "尚未配置百炼 ASR Key（点击菜单打开 config.json）"
            lastErrorText = msg
            updateStatusBarAppearance()
            overlay.showToast(msg, isError: true, duration: 3.5)
            return
        }

        let frontApp = ActiveWindowContext.currentFrontApp()
        let initialAppLabel = PromptBuilder.formatActiveAppContext(appName: frontApp.name, windowTitle: nil)

        Task { @MainActor [weak self] in
            guard let self else { return }
            let granted = await AudioCapture.ensureMicrophonePermission()
            guard granted else {
                let msg = AudioCaptureError.permissionDenied.localizedDescription
                self.lastErrorText = msg
                self.updateStatusBarAppearance()
                self.overlay.showToast("缺少麦克风权限", isError: true, duration: 3.0)
                return
            }

            let pipe = RecordingPipeline(
                config: self.config,
                historyStore: self.historyStore,
                onLiveText: { [weak self] text in
                    Task { @MainActor in
                        self?.overlay.model.livePreview = text
                    }
                }
            )
            self.pipeline = pipe

            do {
                // Non-blocking start: prepares WAV writer + kicks off WebSocket handshake in background,
                // allowing immediate mic capture & capsule display with zero clipped opening syllables.
                try await pipe.start(activeApp: initialAppLabel)
                try self.audioCapture.start(
                    onChunk: { chunk in
                        Task { await pipe.appendAudio(chunk) }
                    },
                    onLevel: { [weak self] level in
                        Task { @MainActor in
                            self?.overlay.model.pushLevel(level)
                        }
                    }
                )

                let now = Date()
                self.state = .recording(startedAt: now)
                self.overlay.showRecording()
                SoundFeedback.play(.start, enabled: self.config.interactionSounds)
                if self.config.muteBackgroundAudio {
                    self.audioMuteController.muteForRecording(delayMs: self.config.interactionSounds ? 140 : 0)
                }
                self.hotkeyManager?.registerCancelEscape { [weak self] in
                    self?.cancelActiveSession()
                }
                self.updateStatusBarAppearance()
                self.startElapsedTimer(since: now)

                // Enrich window title off the main thread so sluggish foreground apps never delay mic startup.
                let appName = frontApp.name
                let appPID = frontApp.pid
                Task.detached(priority: .utility) {
                    let enriched = ActiveWindowContext.resolveLabel(appName: appName, pid: appPID)
                    await pipe.updateActiveApp(enriched)
                }
            } catch {
                self.audioMuteController.restoreIfNeeded()
                await pipe.cancel()
                self.pipeline = nil
                self.state = .idle
                self.hotkeyManager?.unregisterCancelEscape()
                self.lastErrorText = error.localizedDescription
                self.updateStatusBarAppearance()
                self.overlay.showToast("启动录音失败：\(error.localizedDescription)", isError: true, duration: 3.5)
            }
        }
    }

    private func stopAndPolish() {
        stopElapsedTimer()
        guard let pipe = pipeline else {
            audioMuteController.restoreIfNeeded()
            state = .idle
            hotkeyManager?.unregisterCancelEscape()
            overlay.hide()
            updateStatusBarAppearance()
            return
        }

        let targetPID = NSWorkspace.shared.frontmostApplication?.processIdentifier

        audioCapture.stop { finalChunk in
            Task { await pipe.appendAudio(finalChunk) }
        }
        audioMuteController.restoreIfNeeded()

        SoundFeedback.play(.stop, enabled: config.interactionSounds)
        state = .polishing
        overlay.showPolishing(initialStage: .finalizingASR(liveChars: overlay.model.livePreview.count))
        updateStatusBarAppearance()

        polishingTask?.cancel()
        polishingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.pipeline = nil
                self.polishingTask = nil
                if case .polishing = self.state {
                    self.state = .idle
                }
                self.hotkeyManager?.unregisterCancelEscape()
                self.updateStatusBarAppearance()
            }

            do {
                guard let completion = try await pipe.finishAndPolish(onStage: { [weak self] stage in
                    Task { @MainActor in
                        self?.overlay.updatePolishingStage(stage)
                    }
                }) else {
                    self.overlay.showToast("未检测到语音内容", isError: false, duration: 1.5)
                    return
                }

                try Task.checkCancellation()

                let warning = completion.entry.asrWarning
                if let warning { self.lastErrorText = warning }
                let currentPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                if let targetPID, let currentPID, currentPID != targetPID {
                    ClipboardPaster.copyToClipboard(completion.textToOutput)
                    self.overlay.showToast(warning.map { "已复制。\($0)" } ?? "已切换窗口，整理稿已复制（Cmd+V 粘贴）",
                                           isError: warning != nil, duration: 2.8)
                    return
                }

                let outcome = ClipboardPaster.paste(
                    completion.textToOutput,
                    restoreDelayMs: self.config.pasteRestoreDelayMs
                )

                switch outcome {
                case .pasted:
                    if let warning {
                        self.overlay.showToast(warning, isError: true, duration: 3.5)
                    } else if completion.usedRawFallback {
                        self.lastErrorText = completion.entry.errorMessage
                        self.overlay.showToast("润色失败，已贴入 ASR 原文", isError: true, duration: 2.8)
                    } else {
                        self.overlay.hide()
                    }
                case .copiedOnlyNeedsAccessibility:
                    self.overlay.showToast("已复制到剪贴板（请授予辅助功能以自动粘贴）", isError: true, duration: 3.2)
                }
            } catch is CancellationError {
                // Handled by cancelActiveSession()
            } catch {
                if Task.isCancelled { return }
                self.lastErrorText = error.localizedDescription
                self.overlay.showToast("转写失败：\(error.localizedDescription)", isError: true, duration: 3.5)
            }
        }
    }

    @objc private func cancelActiveSession() {
        switch state {
        case .idle:
            hotkeyManager?.unregisterCancelEscape()
        case .recording:
            stopElapsedTimer()
            audioCapture.stop()
            audioMuteController.restoreIfNeeded()
            let pipe = pipeline
            pipeline = nil
            state = .idle
            hotkeyManager?.unregisterCancelEscape()
            SoundFeedback.play(.cancel, enabled: config.interactionSounds)
            overlay.hide()
            updateStatusBarAppearance()
            if let pipe {
                Task { await pipe.cancel() }
            }
        case .polishing:
            polishingTask?.cancel()
            polishingTask = nil
            state = .idle
            hotkeyManager?.unregisterCancelEscape()
            SoundFeedback.play(.cancel, enabled: config.interactionSounds)
            overlay.showToast("已取消整理（ASR 原文已保存在历史记录）", isError: false, duration: 2.0)
            updateStatusBarAppearance()
        }
    }

    private func startElapsedTimer(since start: Date) {
        stopElapsedTimer()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let text = self.formatElapsed(Date().timeIntervalSince(start))
                self.overlay.model.elapsedText = text
                self.updateStatusBarAppearance()
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    // MARK: - Menu Construction

    func menuWillOpen(_ menu: NSMenu) {
        menu.removeAllItems()

        let statusTitle: String
        switch state {
        case .idle:
            statusTitle = "空闲 · \(hotkeyDisplayName()) 开始录音"
        case .recording(let startedAt):
            statusTitle = "录音中 \(formatElapsed(Date().timeIntervalSince(startedAt))) · \(hotkeyDisplayName()) 结束"
        case .polishing:
            statusTitle = "正在整理文字…"
        }
        let header = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let micItem = NSMenuItem(title: "麦克风：\(AudioCapture.currentInputDeviceName())", action: nil, keyEquivalent: "")
        micItem.isEnabled = false
        menu.addItem(micItem)

        if let err = lastErrorText {
            let errItem = NSMenuItem(title: "最近提示：\(String(err.prefix(48)))", action: nil, keyEquivalent: "")
            errItem.isEnabled = false
            menu.addItem(errItem)
        }

        menu.addItem(.separator())

        switch state {
        case .idle:
            let startItem = NSMenuItem(title: "开始录音 (\(hotkeyDisplayName()))", action: #selector(toggleRecording), keyEquivalent: "")
            startItem.target = self
            menu.addItem(startItem)
        case .recording:
            let stopItem = NSMenuItem(title: "结束并整理 (\(hotkeyDisplayName()))", action: #selector(toggleRecording), keyEquivalent: "")
            stopItem.target = self
            menu.addItem(stopItem)

            let cancelItem = NSMenuItem(title: "取消本次录音 (Esc)", action: #selector(cancelActiveSession), keyEquivalent: "")
            cancelItem.target = self
            menu.addItem(cancelItem)
        case .polishing:
            let busyItem = NSMenuItem(title: "正在整理中…", action: nil, keyEquivalent: "")
            busyItem.isEnabled = false
            menu.addItem(busyItem)

            let cancelPolish = NSMenuItem(title: "取消整理，保留原文 (Esc)", action: #selector(cancelActiveSession), keyEquivalent: "")
            cancelPolish.target = self
            menu.addItem(cancelPolish)
        }

        if !ClipboardPaster.isAccessibilityTrusted(prompt: false) {
            menu.addItem(.separator())
            let axItem = NSMenuItem(title: "开启辅助功能权限（自动粘贴需要）", action: #selector(openAccessibility), keyEquivalent: "")
            axItem.target = self
            menu.addItem(axItem)
        }

        menu.addItem(.separator())
        addHistoryMenu(to: menu)
        menu.addItem(.separator())

        let vocabItem = NSMenuItem(title: "打开词表 (vocab.txt)", action: #selector(openVocabFile), keyEquivalent: "")
        vocabItem.target = self
        menu.addItem(vocabItem)

        let configItem = NSMenuItem(title: "打开配置 (config.json)", action: #selector(openConfigFile), keyEquivalent: "")
        configItem.target = self
        menu.addItem(configItem)

        let historyDirItem = NSMenuItem(title: "打开历史与录音目录", action: #selector(openConfigDirectory), keyEquivalent: "")
        historyDirItem.target = self
        menu.addItem(historyDirItem)

        let muteItem = NSMenuItem(title: "录音时自动静音背景声音", action: #selector(toggleMuteBackgroundAudio), keyEquivalent: "")
        muteItem.target = self
        muteItem.state = config.muteBackgroundAudio ? .on : .off
        menu.addItem(muteItem)

        let launchItem = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchItem.target = self
        launchItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(launchItem)

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 Echo", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func addHistoryMenu(to root: NSMenu) {
        let items = historyStore.recent()
        let historyRoot = NSMenuItem(title: "最近记录（\(items.count)）", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        if items.isEmpty {
            let empty = NSMenuItem(title: "暂无转写记录", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            sub.addItem(empty)
        } else {
            let fmt = DateFormatter()
            fmt.dateFormat = "HH:mm"
            for entry in items {
                let badge: String
                switch entry.status {
                case .asrFailed: badge = "[识别失败] "
                case .polishFailed: badge = "[未润色] "
                default: badge = entry.asrWarning == nil ? "" : "[转写可能不完整] "
                }
                let title = "\(fmt.string(from: entry.createdAt)) \(badge)\(entry.preview)"
                let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                let rowSub = NSMenu()
                if entry.status == .asrFailed {
                    let reason = entry.errorMessage?.replacingOccurrences(of: "\n", with: " ") ?? "识别失败"
                    let summary = NSMenuItem(title: String(reason.prefix(80)), action: nil, keyEquivalent: "")
                    summary.isEnabled = false
                    rowSub.addItem(summary)
                } else {
                    row.action = #selector(copyPreferredEntry(_:))
                    row.target = self
                    row.representedObject = entry
                    for (label, action) in [
                        ("复制整理稿", #selector(copyPreferredEntry(_:))),
                        ("复制 ASR 原文", #selector(copyRawEntry(_:))),
                        ("重新润色并复制", #selector(retryPolishEntry(_:)))
                    ] {
                        let item = NSMenuItem(title: label, action: action, keyEquivalent: "")
                        item.target = self
                        item.representedObject = entry
                        rowSub.addItem(item)
                    }
                }

                if let audioPath = entry.audioPath, FileManager.default.fileExists(atPath: audioPath) {
                    let reveal = NSMenuItem(title: "在访达中显示录音文件", action: #selector(revealAudio(_:)), keyEquivalent: "")
                    reveal.target = self
                    reveal.representedObject = audioPath
                    rowSub.addItem(reveal)
                }

                row.submenu = rowSub
                sub.addItem(row)
            }
        }
        historyRoot.submenu = sub
        root.addItem(historyRoot)
    }

    // MARK: - Actions

    @objc private func copyPreferredEntry(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? HistoryEntry else { return }
        ClipboardPaster.copyToClipboard(entry.preferredText)
        overlay.showToast("已复制到剪贴板", duration: 1.5)
    }

    @objc private func copyRawEntry(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? HistoryEntry else { return }
        ClipboardPaster.copyToClipboard(entry.rawText)
        overlay.showToast("已复制 ASR 原文", duration: 1.5)
    }

    @objc private func retryPolishEntry(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? HistoryEntry else { return }
        reloadConfig()
        state = .polishing
        overlay.showPolishing(initialStage: .polishing(PolishProgress(
            generatedChars: 0,
            totalSourceChars: entry.rawText.count,
            previewText: "",
            chunkCount: 1,
            completedChunks: 0
        )))
        hotkeyManager?.registerCancelEscape { [weak self] in
            self?.cancelActiveSession()
        }
        updateStatusBarAppearance()

        polishingTask?.cancel()
        polishingTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.polishingTask = nil
                if case .polishing = self.state {
                    self.state = .idle
                }
                self.hotkeyManager?.unregisterCancelEscape()
                self.updateStatusBarAppearance()
            }
            do {
                let updated = try await RecordingPipeline.retryPolish(
                    entry: entry,
                    config: self.config,
                    historyStore: self.historyStore,
                    onProgress: { [weak self] progress in
                        Task { @MainActor in
                            self?.overlay.updatePolishingStage(.polishing(progress))
                        }
                    }
                )
                try Task.checkCancellation()
                ClipboardPaster.copyToClipboard(updated.preferredText)
                self.overlay.showToast("重新润色完成并已复制", duration: 2.0)
            } catch is CancellationError {
                // Handled by cancelActiveSession()
            } catch {
                if Task.isCancelled { return }
                self.lastErrorText = error.localizedDescription
                self.overlay.showToast("重新润色失败：\(error.localizedDescription)", isError: true, duration: 3.0)
            }
        }
    }

    @objc private func revealAudio(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    @objc private func openAccessibility() {
        _ = ClipboardPaster.isAccessibilityTrusted(prompt: true)
        ClipboardPaster.openAccessibilitySettings()
    }

    @objc private func openVocabFile() {
        ensureDefaultVocabFile()
        NSWorkspace.shared.open(config.resolvedVocabURL)
    }

    @objc private func openConfigFile() {
        NSWorkspace.shared.open(EchoPaths.configFile)
    }

    @objc private func openConfigDirectory() {
        NSWorkspace.shared.open(EchoPaths.configDirectory)
    }

    @objc private func toggleMuteBackgroundAudio() {
        guard reloadConfig() else {
            overlay.showToast("读取配置失败，未覆盖 config.json", isError: true, duration: 2.5)
            return
        }
        config.muteBackgroundAudio.toggle()
        if !config.muteBackgroundAudio {
            audioMuteController.restoreIfNeeded()
        } else if case .recording = state {
            audioMuteController.muteForRecording(delayMs: 0)
        }
        do {
            try ConfigLoader.save(config)
        } catch {
            overlay.showToast("保存静音设置失败：\(error.localizedDescription)", isError: true, duration: 2.5)
        }
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            overlay.showToast("开机自启设置失败（请将 Echo.app 放入 /Applications）", isError: true, duration: 3.0)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
