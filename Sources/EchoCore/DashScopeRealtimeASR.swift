import Foundation

public enum ASRError: Error, LocalizedError {
    case missingAPIKey(String)
    case invalidEndpoint(String)
    case serverError(code: String?, message: String)
    case disconnected(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIKey(let env):
            return "未配置百炼 ASR API Key（请在 ~/.config/echo/config.json 填写 asr.apiKey 或设置环境变量 \(env)）"
        case .invalidEndpoint(let url):
            return "无效的 ASR WebSocket 地址：\(url)"
        case .serverError(let code, let message):
            if let code, !code.isEmpty {
                return "ASR 服务端报错 [\(code)]：\(message)"
            }
            return "ASR 服务端报错：\(message)"
        case .disconnected(let reason):
            return "ASR 连接中断：\(reason)"
        }
    }
}

public enum RealtimeServerEvent: Equatable, Sendable {
    case sessionCreated(id: String?)
    case sessionUpdated
    case partialText(text: String, stash: String)
    case deltaText(delta: String)
    case completed(transcript: String)
    case sessionFinished
    case serverError(code: String?, message: String)
    case ignored(type: String)
}

public enum RealtimeEventParser {
    public static func parse(jsonString: String) -> RealtimeServerEvent {
        guard let data = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String
        else {
            return .ignored(type: "unparseable")
        }

        switch type {
        case "session.created":
            let session = obj["session"] as? [String: Any]
            return .sessionCreated(id: session?["id"] as? String)
        case "session.updated":
            return .sessionUpdated
        case "conversation.item.input_audio_transcription.text":
            let text = (obj["text"] as? String) ?? ""
            let stash = (obj["stash"] as? String) ?? ""
            return .partialText(text: text, stash: stash)
        case "conversation.item.input_audio_transcription.delta":
            let delta = (obj["delta"] as? String) ?? ""
            return .deltaText(delta: delta)
        case "conversation.item.input_audio_transcription.completed":
            let transcript = (obj["transcript"] as? String) ?? ""
            return .completed(transcript: transcript)
        case "session.finished":
            return .sessionFinished
        case "conversation.item.input_audio_transcription.failed":
            let err = obj["error"] as? [String: Any]
            let code = err?["code"] as? String
            let message = (err?["message"] as? String) ?? "转写失败"
            return .serverError(code: code, message: message)
        case "error":
            let err = obj["error"] as? [String: Any]
            let code = err?["code"] as? String
            let message = (err?["message"] as? String) ?? (obj["message"] as? String) ?? "未知服务端错误"
            return .serverError(code: code, message: message)
        default:
            return .ignored(type: type)
        }
    }

    public static func buildSessionUpdatePayload(
        config: ASRConfig,
        corpusText: String,
        eventID: String = UUID().uuidString
    ) throws -> String {
        var transcription: [String: Any] = [:]
        let cleanCorpus = corpusText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanCorpus.isEmpty {
            transcription["corpus"] = ["text": cleanCorpus]
        }

        var session: [String: Any] = [
            "modalities": ["text"],
            "input_audio_format": "pcm",
            "sample_rate": AudioFormat.sampleRate,
            "turn_detection": [
                "type": "server_vad",
                "threshold": config.vadThreshold,
                "silence_duration_ms": config.vadSilenceMs
            ]
        ]
        if !transcription.isEmpty {
            session["input_audio_transcription"] = transcription
        }

        let payload: [String: Any] = [
            "event_id": "evt_\(eventID)",
            "type": "session.update",
            "session": session
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    public static func buildAudioAppendPayload(pcmChunk: Data, eventID: String = UUID().uuidString) throws -> String {
        let payload: [String: Any] = [
            "event_id": "evt_\(eventID)",
            "type": "input_audio_buffer.append",
            "audio": pcmChunk.base64EncodedString()
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        return String(decoding: data, as: UTF8.self)
    }

    public static func buildSessionFinishPayload(eventID: String = UUID().uuidString) throws -> String {
        let payload: [String: Any] = [
            "event_id": "evt_\(eventID)",
            "type": "session.finish"
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [])
        return String(decoding: data, as: UTF8.self)
    }
}

/// Accumulates completed VAD segments + current live partial text across long multi-minute sessions.
public struct TranscriptAccumulator: Equatable, Sendable {
    public private(set) var completedSegments: [String] = []
    public private(set) var currentText: String = ""
    public private(set) var currentStash: String = ""

    public init() {}

    public mutating func apply(_ event: RealtimeServerEvent) {
        switch event {
        case .partialText(let text, let stash):
            currentText = text
            currentStash = stash
        case .deltaText(let delta):
            currentText += delta
        case .completed(let transcript):
            let clean = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty {
                completedSegments.append(clean)
            }
            currentText = ""
            currentStash = ""
        default:
            break
        }
    }

    public mutating func flushPartialAsSegment() {
        let combined = (currentText + currentStash).trimmingCharacters(in: .whitespacesAndNewlines)
        if !combined.isEmpty {
            completedSegments.append(combined)
        }
        currentText = ""
        currentStash = ""
    }

    public var liveText: String {
        let tail = (currentText + currentStash).trimmingCharacters(in: .whitespacesAndNewlines)
        var all = completedSegments
        if !tail.isEmpty {
            all.append(tail)
        }
        return Self.joinSegments(all)
    }

    public static func joinSegments(_ segments: [String]) -> String {
        var result = ""
        for seg in segments {
            let trimmed = seg.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if result.isEmpty {
                result = trimmed
            } else {
                let needsSpace = result.last?.isASCII == true
                    && result.last?.isLetter == true
                    && trimmed.first?.isASCII == true
                    && trimmed.first?.isLetter == true
                result += needsSpace ? " \(trimmed)" : trimmed
            }
        }
        return result
    }
}

public struct ASRResult: Sendable {
    public let transcript: String
    public let segmentCount: Int
    public let reconnectCount: Int
    public let finishLatencyMs: Int

    public init(transcript: String, segmentCount: Int, reconnectCount: Int, finishLatencyMs: Int) {
        self.transcript = transcript
        self.segmentCount = segmentCount
        self.reconnectCount = reconnectCount
        self.finishLatencyMs = finishLatencyMs
    }
}

/// Streaming client for Alibaba Cloud DashScope `qwen3-asr-flash-realtime` with auto-reconnect.
public actor DashScopeRealtimeASR {
    private let config: ASRConfig
    private let corpusText: String
    private let session: URLSession
    private let onUpdate: (@Sendable (String) -> Void)?
    private let onLog: (@Sendable (String) -> Void)?

    private var socketTask: URLSessionWebSocketTask?
    private var receiveLoopTask: Task<Void, Never>?
    private var handshakeFallbackTask: Task<Void, Never>?
    private var accumulator = TranscriptAccumulator()
    private var pendingChunks: [Data] = []
    private var pendingBytes: Int = 0
    private let maxPendingBytes = AudioFormat.bytesPerSecond * 10 // 10 seconds buffer during reconnect

    private var isActive = false
    private var isFinishing = false
    private var isSocketConfigured = false
    private var reconnectCount = 0
    private var lastServerError: String?
    private var finishContinuation: CheckedContinuation<Void, Never>?
    private var configuredWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        config: ASRConfig,
        corpusText: String,
        onUpdate: (@Sendable (String) -> Void)? = nil,
        onLog: (@Sendable (String) -> Void)? = nil
    ) {
        self.config = config
        self.corpusText = corpusText
        let urlConfig = URLSessionConfiguration.default
        urlConfig.timeoutIntervalForRequest = 30
        urlConfig.timeoutIntervalForResource = 3600
        self.session = URLSession(configuration: urlConfig)
        self.onUpdate = onUpdate
        self.onLog = onLog
    }

    public func start() async throws {
        let key = config.resolvedAPIKey()
        guard !key.isEmpty else {
            throw ASRError.missingAPIKey(config.apiKeyEnv)
        }
        guard URL(string: config.endpoint) != nil else {
            throw ASRError.invalidEndpoint(config.endpoint)
        }

        isActive = true
        isFinishing = false
        accumulator = TranscriptAccumulator()
        reconnectCount = 0
        lastServerError = nil

        try await openSocket(apiKey: key)
    }

    public func sendAudioChunk(_ pcmChunk: Data) async {
        guard isActive, !isFinishing, !pcmChunk.isEmpty else { return }

        if isSocketConfigured, let socket = socketTask {
            await sendRawAudio(pcmChunk, on: socket)
        } else {
            enqueuePending(pcmChunk)
        }
    }

    public var currentLiveCharCount: Int {
        accumulator.liveText.count
    }

    public func finish(waitTimeoutSeconds: Double = 6.0) async throws -> ASRResult {
        let stopStart = Date()
        isFinishing = true

        // If user stopped immediately after pressing start while WebSocket is still handshaking,
        // wait briefly for session.update + pendingChunks flush before closing out.
        if !isSocketConfigured, isActive, socketTask != nil {
            await waitForSocketConfigured(timeoutSeconds: 1.8)
        }

        if isSocketConfigured, let socket = socketTask {
            // Send 320ms trailing silence so server_vad cleanly closes the final word
            let silence = Data(repeating: 0, count: (AudioFormat.bytesPerSecond * 320) / 1000)
            await sendRawAudio(silence, on: socket)

            if let finishPayload = try? RealtimeEventParser.buildSessionFinishPayload() {
                try? await socket.send(.string(finishPayload))
                onLog?("-> session.finish")
            }

            await waitForSessionFinished(timeoutSeconds: waitTimeoutSeconds)
        }

        isActive = false
        teardownSocket()

        accumulator.flushPartialAsSegment()
        let finalTranscript = accumulator.liveText
        let finishMs = Int(Date().timeIntervalSince(stopStart) * 1000)

        if finalTranscript.isEmpty, let err = lastServerError {
            throw ASRError.serverError(code: nil, message: err)
        }

        return ASRResult(
            transcript: finalTranscript,
            segmentCount: accumulator.completedSegments.count,
            reconnectCount: reconnectCount,
            finishLatencyMs: finishMs
        )
    }

    public func cancel() {
        isActive = false
        isFinishing = true
        completeConfiguredWaiters()
        completeFinishWaiter()
        teardownSocket()
    }

    private func openSocket(apiKey: String) async throws {
        guard let url = URL(string: config.endpoint) else {
            throw ASRError.invalidEndpoint(config.endpoint)
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")

        let task = session.webSocketTask(with: request)
        self.socketTask = task
        self.isSocketConfigured = false
        task.resume()
        onLog?("ws connecting -> \(url.host ?? config.endpoint)")

        startReceiveLoop(for: task)

        // Return immediately so microphone capture & UI start with zero lag; any initial PCM chunks
        // buffer in `pendingChunks` and flush automatically once `session.update` succeeds.
        handshakeFallbackTask?.cancel()
        handshakeFallbackTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            await self?.sendSessionUpdateIfNeeded(for: task)
        }
    }

    private func sendSessionUpdateIfNeeded(for task: URLSessionWebSocketTask) async {
        guard isActive, !isSocketConfigured, socketTask === task else { return }
        await sendSessionUpdate(on: task)
    }

    private func sendSessionUpdate(on task: URLSessionWebSocketTask) async {
        guard !isSocketConfigured, socketTask === task else { return }
        do {
            let payload = try RealtimeEventParser.buildSessionUpdatePayload(
                config: config,
                corpusText: corpusText
            )
            try await task.send(.string(payload))
            isSocketConfigured = true
            onLog?("-> session.update (vad=\(config.vadSilenceMs)ms, corpusChars=\(corpusText.count))")
            await flushPendingChunks(on: task)
            completeConfiguredWaiters()
        } catch {
            onLog?("session.update send failed: \(error.localizedDescription)")
        }
    }

    private func flushPendingChunks(on task: URLSessionWebSocketTask) async {
        let chunks = pendingChunks
        pendingChunks.removeAll()
        pendingBytes = 0
        for chunk in chunks {
            guard isSocketConfigured, socketTask === task else { break }
            await sendRawAudio(chunk, on: task)
        }
    }

    private func sendRawAudio(_ chunk: Data, on task: URLSessionWebSocketTask) async {
        guard let payload = try? RealtimeEventParser.buildAudioAppendPayload(pcmChunk: chunk) else {
            return
        }
        do {
            try await task.send(.string(payload))
        } catch {
            onLog?("audio chunk send failed: \(error.localizedDescription)")
            enqueuePending(chunk)
            await handleDisconnect(from: task, reason: error.localizedDescription)
        }
    }

    private func enqueuePending(_ chunk: Data) {
        pendingChunks.append(chunk)
        pendingBytes += chunk.count
        while pendingBytes > maxPendingBytes && !pendingChunks.isEmpty {
            pendingBytes -= pendingChunks.removeFirst().count
        }
    }

    private func startReceiveLoop(for task: URLSessionWebSocketTask) {
        receiveLoopTask?.cancel()
        receiveLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await task.receive()
                    guard let self else { return }
                    switch message {
                    case .string(let text):
                        await self.handleMessage(text, from: task)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) {
                            await self.handleMessage(text, from: task)
                        }
                    @unknown default:
                        break
                    }
                } catch {
                    guard let self else { return }
                    await self.handleDisconnect(from: task, reason: error.localizedDescription)
                    return
                }
            }
        }
    }

    private func handleMessage(_ jsonString: String, from task: URLSessionWebSocketTask) async {
        guard socketTask === task else { return }
        let event = RealtimeEventParser.parse(jsonString: jsonString)

        switch event {
        case .sessionCreated(let id):
            onLog?("<- session.created (\(id ?? "-"))")
            await sendSessionUpdate(on: task)
        case .sessionUpdated:
            onLog?("<- session.updated")
        case .partialText, .deltaText:
            accumulator.apply(event)
            onUpdate?(accumulator.liveText)
        case .completed(let transcript):
            accumulator.apply(event)
            onLog?("<- completed (\(transcript.count) chars)")
            onUpdate?(accumulator.liveText)
        case .sessionFinished:
            onLog?("<- session.finished")
            completeFinishWaiter()
        case .serverError(let code, let message):
            lastServerError = code.map { "[\($0)] \(message)" } ?? message
            onLog?("<- error: \(lastServerError ?? message)")
            if isFinishing {
                completeFinishWaiter()
            }
        case .ignored(let type):
            onLog?("<- \(type)")
        }
    }

    private func handleDisconnect(from task: URLSessionWebSocketTask, reason: String) async {
        guard socketTask === task else { return }
        if isFinishing || !isActive {
            completeConfiguredWaiters()
            completeFinishWaiter()
            return
        }

        // Preserve any in-flight partial transcript before reconnecting
        accumulator.flushPartialAsSegment()
        isSocketConfigured = false
        socketTask?.cancel(with: .goingAway, reason: nil)
        socketTask = nil

        reconnectCount += 1
        let delayMs = min(3000, 300 * reconnectCount)
        onLog?("ws dropped (\(reason)), reconnecting #\(reconnectCount) in \(delayMs)ms...")

        try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
        guard isActive, !isFinishing else { return }

        let key = config.resolvedAPIKey()
        guard !key.isEmpty else { return }
        try? await openSocket(apiKey: key)
    }

    private func waitForSocketConfigured(timeoutSeconds: Double) async {
        guard !isSocketConfigured else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.configuredWaiters.append(continuation)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                await self?.completeConfiguredWaiters()
            }
        }
    }

    private func completeConfiguredWaiters() {
        let waiters = configuredWaiters
        configuredWaiters.removeAll()
        for cont in waiters {
            cont.resume()
        }
    }

    private func waitForSessionFinished(timeoutSeconds: Double) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.finishContinuation = continuation
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                await self?.completeFinishWaiter()
            }
        }
    }

    private func completeFinishWaiter() {
        if let cont = finishContinuation {
            finishContinuation = nil
            cont.resume()
        }
    }

    private func teardownSocket() {
        handshakeFallbackTask?.cancel()
        handshakeFallbackTask = nil
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        socketTask?.cancel(with: .normalClosure, reason: nil)
        socketTask = nil
        isSocketConfigured = false
        pendingChunks.removeAll()
        pendingBytes = 0
        completeConfiguredWaiters()
    }
}
