import AppKit
import EchoCore
import Foundation
import ServiceManagement

@MainActor
final class EchoAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum AppState {
        case idle
        case starting
        case recording(startedAt: Date)
        case polishing
    }

    @MainActor
    private final class ActiveSession {
        let id: UUID
        let pipeline: RecordingPipeline
        let levelBridge = AudioLevelBridge()
        var startedAtUptimeNs: UInt64 = 0
        var captureSession: CaptureSession?
        let drained = DispatchGroup()
        var drainTask: Task<Void, Never>?
        var startTask: Task<Void, Never>?
        var contextTask: Task<Void, Never>?
        var polishingTask: Task<Void, Never>?
        var rawSaved = false
        var restoreFailed = false
        var startPID: pid_t?
        var targetPID: pid_t?

        init(id: UUID, pipeline: RecordingPipeline) {
            self.id = id
            self.pipeline = pipeline
        }
    }

    private static let restoreWarning = "未能恢复系统声音，请检查输出设备静音状态"
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let overlay = WaveformOverlayController()
    private let audioMuteController = AudioMuteController()
    private lazy var hotkeyManager = HotkeyManager { [weak self] in self?.toggleRecording() }
    private var hotkeyError: String?
    private var configError: String?
    private var appliedConfigDate: Date?

    private var config: EchoConfig = EchoConfig()
    private let historyStore = HistoryStore()
    private var activeSession: ActiveSession?
    private var state: AppState = .idle
    private var elapsedTimer: Timer?
    private var lastErrorText: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        reloadConfig()
        setupStatusItem()

        if !ClipboardPaster.isAccessibilityTrusted(prompt: false) {
            overlay.showToast("Echo 已启动（请在系统设置授予辅助功能以自动粘贴）", isError: false, duration: 3.5)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopElapsedTimer()
        overlay.hide()
        let session = activeSession
        activeSession = nil
        session?.captureSession?.stop(drainTail: true)
        let _ = session?.drained.wait(timeout: .now() + .seconds(2))
        do {
            try session?.pipeline.flushActiveWAVForTermination()
        } catch {
            NSLog("Echo 退出时录音保存失败：%@", error.localizedDescription)
        }
        session?.startTask?.cancel()
        session?.drainTask?.cancel()
        session?.contextTask?.cancel()
        session?.polishingTask?.cancel()
        if let pipe = session?.pipeline { Task { await pipe.cancel(keepingAudio: true) } }
        hotkeyManager.unregister()
        if !audioMuteController.restoreIfNeeded() { NSLog("%@", Self.restoreWarning) }
    }

    @discardableResult
    private func reloadConfig() -> Bool {
        do {
            let modified = configModificationDate
            config = try ConfigLoader.load()
            configError = nil
            if case .idle = state {
                applyHotkey()
                appliedConfigDate = modified
            }
            historyStore.updateRetention(
                limit: config.historyLimit,
                keepRecordings: config.keepAudioRecordings
            )
            ensureDefaultVocabFile()
            return true
        } catch {
            configError = "读取配置失败：\(error.localizedDescription)"
            return false
        }
    }

    private func ensureDefaultVocabFile() {
        do {
            try Vocab.ensureStarterFile(at: config.resolvedVocabURL)
        } catch {
            lastErrorText = "无法创建初始词表，请检查词表路径和权限"
        }
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        statusItem.menu = menu
        updateStatusBarAppearance()
    }

    private var configModificationDate: Date? {
        try? EchoPaths.configFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    private func refreshConfigIfNeeded() {
        guard case .idle = state else { return }
        if appliedConfigDate == nil || appliedConfigDate != configModificationDate || configError != nil || hotkeyError != nil {
            reloadConfig()
        }
    }

    private func applyHotkey() {
        do {
            let requested = try NormalizedHotkey(config.hotkey)
            hotkeyError = hotkeyManager.register(requested) ? nil : "热键 \(requested.displayName) 注册失败，可能被其他软件占用"
        } catch {
            hotkeyError = error.localizedDescription
        }
    }

    private func hotkeyDisplayName() -> String {
        hotkeyManager.activeHotkey?.displayName ?? "未注册热键"
    }

    private func updateStatusBarAppearance() {
        guard let button = statusItem.button else { return }
        switch state {
        case .idle:
            let hasError = configError != nil || hotkeyError != nil || lastErrorText != nil
            let symbol = hasError ? "exclamationmark.triangle" : "waveform"
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Echo")
            button.title = ""
        case .starting:
            button.image = NSImage(systemSymbolName: "mic", accessibilityDescription: "正在启动录音")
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

    private func beginSession(_ session: ActiveSession, state: AppState) {
        activeSession = session
        self.state = state
        overlay.model.audioWarning = nil
        lastErrorText = nil
        let id = session.id
        let cancel = { [weak self] in
            guard let self, self.activeSession?.id == id else { return }
            self.cancelActiveSession()
        }
        overlay.model.onCancel = cancel
        hotkeyManager.registerCancelEscape(onCancel: cancel)
        updateStatusBarAppearance()
    }

    private func endSession(_ session: ActiveSession) {
        guard activeSession?.id == session.id else { return }
        session.contextTask?.cancel()
        activeSession = nil
        state = .idle
        stopElapsedTimer()
        hotkeyManager.unregisterCancelEscape()
        overlay.model.onCancel = nil
        refreshConfigIfNeeded()
        if session.restoreFailed {
            let warning = Self.restoreWarning
            lastErrorText = warning
            overlay.showToast(warning, isError: true, duration: 4)
        }
        updateStatusBarAppearance()
    }

    private func restoreAudio(for session: ActiveSession) {
        guard activeSession?.id == session.id else { return }
        session.restoreFailed = !audioMuteController.restoreIfNeeded()
        if session.restoreFailed {
            lastErrorText = Self.restoreWarning
            overlay.model.audioWarning = Self.restoreWarning
        } else if overlay.model.audioWarning == Self.restoreWarning {
            overlay.model.audioWarning = nil
            if lastErrorText == Self.restoreWarning { lastErrorText = nil }
        }
    }

    private func configurationReady() -> Bool {
        guard reloadConfig() else {
            updateStatusBarAppearance()
            overlay.showToast(configError ?? "配置读取失败", isError: true, duration: 3.5)
            return false
        }
        return true
    }

    @objc private func toggleRecording() {
        switch state {
        case .idle:
            startRecording()
        case .recording:
            stopAndPolish()
        case .starting, .polishing:
            break
        }
    }

    @objc private func startRecording() {
        guard case .idle = state, configurationReady() else { return }
        guard !config.asr.resolvedAPIKey().isEmpty else {
            let msg = "尚未配置百炼 ASR Key（点击菜单打开 config.json）"
            lastErrorText = msg
            updateStatusBarAppearance()
            overlay.showToast(msg, isError: true, duration: 3.5)
            return
        }

        let id = UUID()
        let pipe = RecordingPipeline(config: config, historyStore: historyStore, onLiveText: { [weak self] text in
            Task { @MainActor in
                guard let self, self.activeSession?.id == id, case .recording = self.state else { return }
                self.overlay.model.livePreview = text
            }
        })
        let session = ActiveSession(id: id, pipeline: pipe)
        beginSession(session, state: .starting)
        let front = ActiveWindowContext.currentFrontApp()
        session.startPID = front.pid
        let label = PromptBuilder.formatActiveAppContext(appName: front.name, windowTitle: nil)

        session.startTask = Task { @MainActor [weak self] in
            guard let self, self.activeSession?.id == id, !Task.isCancelled else { return }
            defer {
                if self.activeSession?.id == id { session.startTask = nil }
            }
            do {
                let granted = await AudioCapture.ensureMicrophonePermission()
                guard self.activeSession?.id == id, !Task.isCancelled else { return }
                guard granted else { throw AudioCaptureError.permissionDenied }

                try await pipe.start(activeApp: label)
                guard self.activeSession?.id == id, !Task.isCancelled else {
                    await pipe.cancel()
                    return
                }
                let capture = try AudioCapture.start(
                    levelBridge: session.levelBridge,
                    onInterruption: { [weak self] in
                        guard let self, self.activeSession?.id == id, case .recording = self.state else { return }
                        self.stopAndPolish(interrupted: true)
                    }
                )
                guard self.activeSession?.id == id, !Task.isCancelled else {
                    capture.stop(drainTail: false)
                    await pipe.cancel()
                    return
                }
                session.startedAtUptimeNs = AudioLevelBridge.nowUptimeNs()
                session.captureSession = capture
                let drained = session.drained
                drained.enter()
                // No MainActor dependency: termination may synchronously wait for this consumer.
                session.drainTask = Task.detached(priority: .userInitiated) { [chunks = capture.chunks] in
                    defer { drained.leave() }
                    for await chunk in chunks {
                        guard !Task.isCancelled else { break }
                        await pipe.appendAudio(chunk)
                    }
                }

                let now = Date()
                self.state = .recording(startedAt: now)
                self.overlay.showRecording(bridge: session.levelBridge, startedAtUptimeNs: session.startedAtUptimeNs)
                SoundFeedback.play(.start, enabled: self.config.interactionSounds)
                if self.config.muteBackgroundAudio {
                    self.audioMuteController.muteForRecording(delayMs: self.config.interactionSounds ? 140 : 0)
                }
                self.updateStatusBarAppearance()
                self.startElapsedTimer(since: now, sessionID: id)

                session.contextTask = Task.detached(priority: .utility) { [weak self] in
                    let enriched = ActiveWindowContext.resolveLabel(appName: front.name, pid: front.pid)
                    guard !Task.isCancelled, await self?.activeSession?.id == id else { return }
                    await pipe.updateActiveApp(enriched)
                }
            } catch {
                await pipe.cancel()
                guard self.activeSession?.id == id, !Task.isCancelled else { return }
                self.lastErrorText = error.localizedDescription
                self.overlay.showToast("启动录音失败：\(error.localizedDescription)", isError: true, duration: 3.5)
                self.endSession(session)
            }
        }
    }

    private func stopAndPolish(interrupted: Bool = false) {
        guard case .recording = state, let session = activeSession,
              let capture = session.captureSession else { return }
        let pipe = session.pipeline
        stopElapsedTimer()
        let target = ActiveWindowContext.currentFrontApp()
        session.targetPID = target.pid
        session.contextTask?.cancel()
        let drained = capture.stop(drainTail: true)
        let captureInterrupted = interrupted || !drained
        session.captureSession = nil
        restoreAudio(for: session)
        state = .polishing
        if captureInterrupted {
            overlay.model.audioWarning = "麦克风采集中断，正在保留录音"
        }
        SoundFeedback.play(.stop, enabled: config.interactionSounds)
        overlay.showPolishing(initialStage: .finalizingASR(liveChars: overlay.model.livePreview.count))
        updateStatusBarAppearance()

        let id = session.id
        session.polishingTask = Task { @MainActor [weak self] in
            await session.drainTask?.value
            await pipe.updateActiveApp(startPID: session.startPID, targetPID: target.pid, targetName: target.name)
            guard let self, self.activeSession?.id == id, !Task.isCancelled else {
                await pipe.cancel(keepingAudio: true)
                return
            }
            defer { self.endSession(session) }
            do {
                let result = try await pipe.finishAndPolish(captureInterrupted: captureInterrupted) { [weak self] stage in
                    Task { @MainActor in
                        guard let self, let owner = self.activeSession, owner.id == id,
                              case .polishing = self.state else { return }
                        if case .rawSaved = stage { owner.rawSaved = true }
                        self.overlay.updatePolishingStage(stage)
                    }
                }
                guard self.activeSession?.id == id, !Task.isCancelled else { return }
                guard let completion = result else {
                    self.overlay.showToast("未检测到语音内容", duration: 1.5)
                    return
                }
                if captureInterrupted {
                    let warning = completion.entry.asrWarning ?? "麦克风采集中断，已保留录音"
                    self.lastErrorText = warning
                    self.overlay.showToast(warning, isError: true, duration: 4)
                    return
                }
                self.output(completion, targetPID: session.targetPID)
            } catch {
                guard self.activeSession?.id == id, !Task.isCancelled else { return }
                var message = error.localizedDescription
                if case PipelineFailure.asrFailed = error {
                    message += "，录音已留底，可在历史菜单中打开"
                } else if case PipelineFailure.history = error {
                    message += "，请在录音目录查找留底"
                }
                self.lastErrorText = message
                self.overlay.showToast("转写失败：\(message)", isError: true, duration: 3.5)
            }
        }
    }

    private func output(_ completion: PipelineCompletion, targetPID: pid_t?) {
        let warning = completion.entry.asrWarning
        if let warning { lastErrorText = warning }
        let currentPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard let targetPID, let currentPID, currentPID == targetPID else {
            let reason = targetPID == nil || currentPID == nil ? "无法确认前台应用" : "已切换应用"
            copyText(completion.textToOutput, message: "\(reason)，已复制（Cmd+V 粘贴）", warning: warning)
            return
        }

        let outcome = ClipboardPaster.paste(completion.textToOutput, expectedPID: targetPID,
                                            restoreDelayMs: config.pasteRestoreDelayMs)
        switch outcome {
        case .pasted:
            if let warning {
                overlay.showToast(warning, isError: true, duration: 3.5)
            } else if completion.usedRawFallback {
                lastErrorText = completion.entry.errorMessage
                overlay.showToast("润色失败，已贴入 ASR 原文", isError: true, duration: 2.8)
            } else {
                overlay.hide()
            }
        case .pasteFailed:
            showPasteFailure()
        case .copiedDueToAppSwitch:
            overlay.showToast("前台应用已变化或无法确认，已复制（Cmd+V 粘贴）" + (warning.map { "。\($0)" } ?? ""),
                              isError: warning != nil, duration: 2.8)
        case .copiedOnlyNeedsAccessibility:
            overlay.showToast("已复制到剪贴板（请授予辅助功能以自动粘贴）", isError: true, duration: 3.2)
        }
    }

    private func copyText(_ text: String, message: String, warning: String? = nil, source: ToastSource = .session) {
        guard ClipboardPaster.copyToClipboard(text) else {
            showPasteFailure(source: source)
            return
        }
        overlay.showToast(message + (warning.map { "。\($0)" } ?? ""), isError: warning != nil, duration: 2.8, source: source)
    }

    private func showPasteFailure(source: ToastSource = .session) {
        let message = "无法写入剪贴板或发送粘贴快捷键，请从最近记录复制"
        lastErrorText = message
        overlay.showToast(message, isError: true, duration: 3.5, source: source)
        updateStatusBarAppearance()
    }

    @objc private func stopFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, activeSession?.id == id else { return }
        stopAndPolish()
    }

    @objc private func cancelFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, activeSession?.id == id else { return }
        cancelActiveSession()
    }

    private func cancelActiveSession() {
        guard let session = activeSession else { return }
        switch state {
        case .idle:
            return
        case .starting, .recording:
            session.startTask?.cancel()
            session.captureSession?.stop(drainTail: false)
            session.captureSession = nil
            session.drainTask?.cancel()
            restoreAudio(for: session)
            overlay.hide()
            Task { [pipe = session.pipeline] in await pipe.cancel() }
        case .polishing:
            // Leave the local consumer running. Its owner will close the WAV after the last chunk.
            session.polishingTask?.cancel()
            let message = session.rawSaved ? "已取消整理（ASR 原文已保存在历史记录）" : "已取消转写"
            overlay.showToast(message, duration: 2)
        }
        SoundFeedback.play(.cancel, enabled: config.interactionSounds)
        endSession(session)
    }

    private func startElapsedTimer(since start: Date, sessionID: UUID) {
        stopElapsedTimer()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.activeSession?.id == sessionID, case .recording = self.state else { return }
                self.overlay.checkNoAudioTimeout()
                self.overlay.model.elapsedText = self.formatElapsed(Date().timeIntervalSince(start))
                self.updateStatusBarAppearance()
            }
        }
        elapsedTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    // MARK: - Menu Construction

    func menuWillOpen(_ menu: NSMenu) {
        refreshConfigIfNeeded()
        updateStatusBarAppearance()
        menu.removeAllItems()

        let statusTitle: String
        switch state {
        case .idle:
            statusTitle = "空闲 · \(hotkeyDisplayName()) 开始录音"
        case .starting:
            statusTitle = "正在启动录音…"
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

        if let warning = config.llm.missingKeyWarning() {
            let item = NSMenuItem(title: warning, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        for err in [configError, hotkeyError, lastErrorText].compactMap({ $0 }) {
            let errItem = NSMenuItem(title: "最近提示：\(String(err.prefix(48)))", action: nil, keyEquivalent: "")
            errItem.isEnabled = false
            menu.addItem(errItem)
        }

        menu.addItem(.separator())

        switch state {
        case .idle:
            let startItem = NSMenuItem(title: "开始录音 (\(hotkeyDisplayName()))", action: #selector(startRecording), keyEquivalent: "")
            startItem.target = self
            menu.addItem(startItem)
        case .starting:
            addCancelItem("取消启动 (Esc)", to: menu)
        case .recording:
            let stopItem = NSMenuItem(title: "结束并整理 (\(hotkeyDisplayName()))", action: #selector(stopFromMenu(_:)), keyEquivalent: "")
            stopItem.target = self
            stopItem.representedObject = activeSession?.id
            menu.addItem(stopItem)
            addCancelItem("取消本次录音 (Esc)", to: menu)
        case .polishing:
            addCancelItem(activeSession?.rawSaved == true ? "取消整理，保留原文 (Esc)" : "取消转写 (Esc)", to: menu)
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
        let versionItem = NSMenuItem(title: "版本 \(appVersionDisplay())", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(versionItem)

        let quitItem = NSMenuItem(title: "退出 Echo", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func appVersionDisplay() -> String {
        let info = Bundle.main.infoDictionary
        if let build = info?["EchoBuildVersion"] as? String, !build.isEmpty {
            return build
        }
        if let short = info?["CFBundleShortVersionString"] as? String, !short.isEmpty {
            return short.hasPrefix("v") ? short : "v\(short)"
        }
        return "dev"
    }

    private func addCancelItem(_ title: String, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: #selector(cancelFromMenu(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = activeSession?.id
        menu.addItem(item)
    }

    private func addHistoryMenu(to root: NSMenu) {
        let (items, totalCount) = historyStore.recentPage(limit: 20)
        let countLabel = totalCount > items.count ? "\(items.count) / \(totalCount)" : "\(items.count)"
        let historyRoot = NSMenuItem(title: "最近记录（\(countLabel)）", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        if items.isEmpty {
            let empty = NSMenuItem(title: "暂无转写记录", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            sub.addItem(empty)
        } else {
            let fmt = HistoryMenuTime()
            for entry in items {
                let badge: String
                switch entry.status {
                case .asrFailed: badge = "[识别失败] "
                case .polishFailed: badge = "[未润色] "
                default: badge = entry.asrWarning == nil ? "" : "[转写可能不完整] "
                }
                let audioBadge = entry.audioWarning == nil ? "" : "[录音文件异常] "
                let title = "\(fmt.string(from: entry.createdAt)) \(audioBadge)\(badge)\(entry.preview)"
                let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                let rowSub = NSMenu()
                rowSub.autoenablesItems = false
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
                        if action == #selector(retryPolishEntry(_:)) {
                            item.isEnabled = activeSession == nil && config.llm.enabled
                        }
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
        copyText(entry.preferredText, message: "已复制到剪贴板", source: .menu)
    }

    @objc private func copyRawEntry(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? HistoryEntry else { return }
        copyText(entry.rawText, message: "已复制 ASR 原文", source: .menu)
    }

    @objc private func retryPolishEntry(_ sender: NSMenuItem) {
        guard case .idle = state, let entry = sender.representedObject as? HistoryEntry,
              entry.status != .asrFailed, configurationReady() else { return }
        guard config.llm.enabled else {
            overlay.showToast("未启用润色功能", isError: true, duration: 2.5)
            return
        }
        let id = UUID()
        let pipe = RecordingPipeline(config: config, historyStore: historyStore)
        let session = ActiveSession(id: id, pipeline: pipe)
        session.rawSaved = true
        beginSession(session, state: .polishing)
        overlay.showPolishing(initialStage: .polishing(PolishProgress(
            generatedChars: 0, totalSourceChars: entry.rawText.count, previewText: "",
            chunkCount: 1, completedChunks: 0
        )))

        session.polishingTask = Task { @MainActor [weak self] in
            guard let self, self.activeSession?.id == id, !Task.isCancelled else { return }
            defer { self.endSession(session) }
            do {
                let updated = try await pipe.retryPolish(entry: entry) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.activeSession?.id == id else { return }
                        self.overlay.updatePolishingStage(.polishing(progress))
                    }
                }
                guard self.activeSession?.id == id, !Task.isCancelled else { return }
                self.copyText(updated.preferredText, message: "重新润色完成并已复制")
            } catch {
                guard self.activeSession?.id == id, !Task.isCancelled else { return }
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
            overlay.showToast("读取配置失败，未覆盖 config.json", isError: true, duration: 2.5, source: .menu)
            return
        }
        config.muteBackgroundAudio.toggle()
        if !config.muteBackgroundAudio {
            if let session = activeSession {
                restoreAudio(for: session)
            } else if !audioMuteController.restoreIfNeeded() {
                lastErrorText = Self.restoreWarning
                overlay.showToast(Self.restoreWarning, isError: true, duration: 4)
                updateStatusBarAppearance()
            }
        } else if case .recording = state {
            audioMuteController.muteForRecording(delayMs: 0)
        }
        do {
            try ConfigLoader.save(config)
        } catch {
            let message = "保存静音设置失败：\(error.localizedDescription)"
            lastErrorText = message
            overlay.showToast(message, isError: true, duration: 2.5, source: .menu)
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
            let message = "开机自启设置失败（请将 Echo.app 放入 /Applications）"
            lastErrorText = message
            overlay.showToast(message, isError: true, duration: 3.0, source: .menu)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
