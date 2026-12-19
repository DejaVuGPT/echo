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
            return "无效的 ASR WebSocket 地址：\(ErrorSanitizer.endpointSummary(url))"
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
    case protocolError(String)
    case ignored(type: String)
}

public enum RealtimeEventParser {
    public static func parse(jsonString: String) -> RealtimeServerEvent {
        guard let data = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String, !type.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return .protocolError("无效的 JSON 或缺少事件类型")
        }

        switch type {
        case "session.created":
            let session = obj["session"] as? [String: Any]
            return .sessionCreated(id: session?["id"] as? String)
        case "session.updated":
            return .sessionUpdated
        case "conversation.item.input_audio_transcription.text":
            guard let text = obj["text"] as? String, obj["stash"] == nil || obj["stash"] is String else {
                return .protocolError("无效的实时文本")
            }
            return .partialText(text: text, stash: obj["stash"] as? String ?? "")
        case "conversation.item.input_audio_transcription.delta":
            guard let delta = obj["delta"] as? String else { return .protocolError("缺少增量文本") }
            return .deltaText(delta: delta)
        case "conversation.item.input_audio_transcription.completed":
            guard let transcript = obj["transcript"] as? String else { return .protocolError("缺少最终文本") }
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
            guard !clean.isEmpty else {
                flushPartialAsSegment()
                return
            }
            completedSegments.append(clean)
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

    public let serverConfirmedFinish: Bool
    public let droppedAudioBytes: Int
    public let encounteredTransportError: Bool

    public init(
        transcript: String, segmentCount: Int, reconnectCount: Int, finishLatencyMs: Int,
        serverConfirmedFinish: Bool = true, droppedAudioBytes: Int = 0, encounteredTransportError: Bool = false
    ) {
        self.transcript = transcript
        self.segmentCount = segmentCount
        self.reconnectCount = reconnectCount
        self.finishLatencyMs = finishLatencyMs
        self.serverConfirmedFinish = serverConfirmedFinish
        self.droppedAudioBytes = droppedAudioBytes
        self.encounteredTransportError = encounteredTransportError
    }
}

package protocol RealtimeWebSocketTask: AnyObject, Sendable {
    func resume()
    func sendText(_ text: String) async throws
    func receiveText() async throws -> String
    func cancel(closeCode: URLSessionWebSocketTask.CloseCode)
}

private final class URLSessionRealtimeWebSocketTask: RealtimeWebSocketTask {
    private let task: URLSessionWebSocketTask

    init(_ task: URLSessionWebSocketTask) {
        self.task = task
    }

    func resume() { task.resume() }

    func sendText(_ text: String) async throws {
        try await task.send(.string(text))
    }

    func receiveText() async throws -> String {
        while true {
            switch try await task.receive() {
            case .string(let text):
                return text
            case .data(let data):
                return String(data: data, encoding: .utf8) ?? "" // Invalid UTF-8 must also flag the session.
            @unknown default:
                continue
            }
        }
    }

    func cancel(closeCode: URLSessionWebSocketTask.CloseCode) {
        task.cancel(with: closeCode, reason: nil)
    }
}

/// Streaming client for Alibaba Cloud DashScope `qwen3-asr-flash-realtime` with auto-reconnect.
public actor DashScopeRealtimeASR {
    private enum ConnectionPhase {
        case idle, connecting, configuring, ready, finishing, finished, cancelled
    }

    private static let sharedSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 3600
        return URLSession(configuration: configuration)
    }()

    private let config: ASRConfig
    private let corpusText: String
    private let webSocketFactory: @Sendable (URLRequest) -> any RealtimeWebSocketTask
    private let handshakeFallbackDelayMs: UInt64
    private let updateConfirmTimeoutMs: UInt64
    private let reconnectBaseDelayMs: UInt64
    private let onUpdate: (@Sendable (String) -> Void)?
    private let onLog: (@Sendable (String) -> Void)?

    private var phase: ConnectionPhase = .idle
    private var connectionGeneration = 0
    private var request: URLRequest?
    private var socketTask: (any RealtimeWebSocketTask)?
    private var receiveLoopTask: Task<Void, Never>?
    private var handshakeTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var updateAcknowledged = false
    private var reconnectCount = 0
    private var accumulator = TranscriptAccumulator()
    private var lastServerError: ASRError?
    private var hasReceivedSessionFinished = false
    private var encounteredTransportError = false

    private var outboundQueue: [Data] = []
    private var outboundBytes = 0
    private var queueHead = 0
    private let maxOutboundBytes = AudioFormat.bytesPerSecond * 10
    private var droppedAudioBytes = 0
    private var drainTask: Task<Void, Never>?
    private var isDrainingOutbound: Bool { drainTask != nil }

    // One stop operation spans reconnects. Individual callers have independent cancellation tokens.
    private var finishStart: ContinuousClock.Instant?
    private var finishDeadline: ContinuousClock.Instant?
    private var readyDeadline: ContinuousClock.Instant?
    private var timeoutTask: Task<Void, Never>?
    private var finishWaiters: [UUID: CheckedContinuation<ASRResult, Error>] = [:]
    private var terminalResult: Result<ASRResult, Error>?

    public init(
        config: ASRConfig,
        corpusText: String,
        onUpdate: (@Sendable (String) -> Void)? = nil,
        onLog: (@Sendable (String) -> Void)? = nil
    ) {
        self.init(
            config: config, corpusText: corpusText, onUpdate: onUpdate, onLog: onLog,
            webSocketFactory: { URLSessionRealtimeWebSocketTask(Self.sharedSession.webSocketTask(with: $0)) },
            handshakeFallbackDelayMs: 250, updateConfirmTimeoutMs: 500, reconnectBaseDelayMs: 300
        )
    }

    package init(
        config: ASRConfig,
        corpusText: String,
        onUpdate: (@Sendable (String) -> Void)? = nil,
        onLog: (@Sendable (String) -> Void)? = nil,
        webSocketFactory: @escaping @Sendable (URLRequest) -> any RealtimeWebSocketTask,
        handshakeFallbackDelayMs: UInt64,
        updateConfirmTimeoutMs: UInt64,
        reconnectBaseDelayMs: UInt64
    ) {
        self.config = config
        self.corpusText = corpusText
        self.webSocketFactory = webSocketFactory
        self.handshakeFallbackDelayMs = handshakeFallbackDelayMs
        self.updateConfirmTimeoutMs = updateConfirmTimeoutMs
        self.reconnectBaseDelayMs = min(3000, reconnectBaseDelayMs)
        self.onUpdate = onUpdate
        self.onLog = onLog
    }

    public func start() async throws {
        try Task.checkCancellation()
        guard phase == .idle || phase == .cancelled || phase == .finished else { return }
        let key = config.resolvedAPIKey()
        guard !key.isEmpty else { throw ASRError.missingAPIKey(config.apiKeyEnv) }
        guard let url = URL(string: config.endpoint, encodingInvalidCharacters: false),
              ["ws", "wss"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else {
            throw ASRError.invalidEndpoint(ErrorSanitizer.endpointSummary(config.endpoint, apiKey: key))
        }

        accumulator = TranscriptAccumulator()
        outboundQueue.removeAll()
        outboundBytes = 0
        reconnectCount = 0
        lastServerError = nil
        hasReceivedSessionFinished = false
        encounteredTransportError = false
        droppedAudioBytes = 0
        finishStart = nil
        finishDeadline = nil
        readyDeadline = nil
        terminalResult = nil
        var request = URLRequest(url: url)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")
        openSocket(request)
    }

    public var currentLiveCharCount: Int { accumulator.liveText.count }

    public func sendAudioChunk(_ pcmChunk: Data) async {
        guard !pcmChunk.isEmpty, finishStart == nil else { return }
        guard phase == .connecting || phase == .configuring || phase == .ready else {
            if phase == .finished { droppedAudioBytes += pcmChunk.count }
            return
        }
        outboundQueue.append(pcmChunk)
        outboundBytes += pcmChunk.count
        while outboundBytes > maxOutboundBytes {
            droppedAudioBytes += removeHead()
        }
        startDrainIfNeeded()
    }

    @discardableResult
    private func removeHead() -> Int {
        let count = outboundQueue.removeFirst().count
        outboundBytes -= count
        queueHead += 1
        return count
    }

    private func openSocket(_ request: URLRequest) {
        connectionGeneration += 1
        let gen = connectionGeneration
        self.request = request
        phase = .connecting
        updateAcknowledged = false
        let socket = webSocketFactory(request)
        socketTask = socket
        socket.resume()
        onLog?("ws connecting")
        receiveLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let text = try await socket.receiveText()
                    guard let self, await self.handleMessage(text, generation: gen) else { return }
                } catch {
                    await self?.handleDisconnect(generation: gen)
                    return
                }
            }
        }
        handshakeTask = Task { [weak self, handshakeFallbackDelayMs] in
            do { try await Task.sleep(for: .milliseconds(handshakeFallbackDelayMs)) } catch { return }
            await self?.sendSessionUpdate(generation: gen)
        }
        armDeadline()
    }

    private func sendSessionUpdate(generation gen: Int) {
        guard gen == connectionGeneration, phase == .connecting, let socket = socketTask else { return }
        phase = .configuring
        handshakeTask?.cancel()
        updateTask = Task { [weak self, config, corpusText] in
            do {
                try Task.checkCancellation()
                let payload = try RealtimeEventParser.buildSessionUpdatePayload(config: config, corpusText: corpusText)
                try await socket.sendText(payload)
                await self?.updateSent(generation: gen)
            } catch {
                await self?.handleDisconnect(generation: gen)
            }
        }
    }

    private func updateSent(generation gen: Int) {
        guard gen == connectionGeneration, phase == .configuring else { return }
        updateTask = nil
        onLog?("-> session.update")
        // A very fast server can acknowledge before sendText resumes.
        if updateAcknowledged {
            becomeReady(generation: gen)
        } else {
            handshakeTask = Task { [weak self, updateConfirmTimeoutMs] in
                do { try await Task.sleep(for: .milliseconds(updateConfirmTimeoutMs)) } catch { return }
                await self?.becomeReady(generation: gen)
            }
        }
    }

    private func becomeReady(generation gen: Int) {
        guard gen == connectionGeneration, phase == .configuring, updateTask == nil,
              !expireIfNeeded() else { return }
        handshakeTask?.cancel()
        handshakeTask = nil
        phase = .ready
        onLog?("ws ready")
        readyDeadline = nil
        armDeadline()
        startDrainIfNeeded()
    }

    private func startDrainIfNeeded() {
        guard phase == .ready, !isDrainingOutbound, let socket = socketTask,
              !outboundQueue.isEmpty || finishStart != nil else { return }
        let gen = connectionGeneration
        drainTask = Task { [weak self] in
            await self?.drainOutbound(on: socket, generation: gen)
        }
    }

    private func drainOutbound(on socket: any RealtimeWebSocketTask, generation gen: Int) async {
        guard gen == connectionGeneration, phase == .ready, !expireIfNeeded() else { return }
        do {
            while let chunk = outboundQueue.first {
                let head = queueHead
                try await socket.sendText(RealtimeEventParser.buildAudioAppendPayload(pcmChunk: chunk))
                guard gen == connectionGeneration, phase == .ready else { return }
                if head == queueHead {
                    removeHead()
                } else {
                    // Overflow evicted this in-flight head, but the send did succeed.
                    droppedAudioBytes -= chunk.count
                }
                if expireIfNeeded() { return }
            }
            guard finishStart != nil else {
                drainTask = nil
                return
            }

            phase = .finishing
            let silence = Data(repeating: 0, count: AudioFormat.bytesPerSecond * 320 / 1000)
            try await socket.sendText(RealtimeEventParser.buildAudioAppendPayload(pcmChunk: silence))
            guard gen == connectionGeneration, phase == .finishing, !expireIfNeeded() else { return }
            try await socket.sendText(RealtimeEventParser.buildSessionFinishPayload())
            guard gen == connectionGeneration, phase == .finishing else { return }
            drainTask = nil
            onLog?("-> session.finish")
        } catch {
            handleDisconnect(generation: gen)
        }
    }

    private func handleMessage(_ text: String, generation gen: Int) -> Bool {
        guard gen == connectionGeneration, !expireIfNeeded() else { return false }
        let event = RealtimeEventParser.parse(jsonString: text)
        switch event {
        case .sessionCreated:
            onLog?("<- session.created")
            sendSessionUpdate(generation: gen)
        case .sessionUpdated:
            if phase == .configuring {
                updateAcknowledged = true
                becomeReady(generation: gen)
            }
            onLog?("<- session.updated")
        case .partialText, .deltaText, .completed:
            accumulator.apply(event)
            onUpdate?(accumulator.liveText)
        case .sessionFinished:
            hasReceivedSessionFinished = true
            onLog?("<- session.finished")
            finishConnection()
        case .serverError(let code, let message):
            encounteredTransportError = true
            let key = config.resolvedAPIKey()
            lastServerError = .serverError(
                code: code.map { ErrorSanitizer.redact($0, apiKey: key) },
                message: ErrorSanitizer.redact(message, apiKey: key)
            )
            onLog?("<- ASR server error")
            finishConnection()
        case .protocolError:
            // Keep listening for valid text. A later session.finished cannot certify silence.
            encounteredTransportError = true
            onLog?("<- ASR protocol error")
        case .ignored:
            break
        }
        return gen == connectionGeneration
    }

    private func handleDisconnect(generation gen: Int) {
        guard gen == connectionGeneration else { return }
        connectionGeneration += 1
        encounteredTransportError = true
        guard phase != .finishing, let request else {
            finishConnection()
            return
        }
        accumulator.flushPartialAsSegment()
        teardownSocket()
        phase = .connecting
        reconnectCount += 1
        let delayMs = min(3000, reconnectBaseDelayMs * UInt64(reconnectCount))
        onLog?("ws dropped, reconnecting #\(reconnectCount) in \(delayMs)ms")
        let token = connectionGeneration
        reconnectTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(delayMs)) } catch { return }
            await self?.reconnect(request, generation: token)
        }
        armDeadline()
    }

    private func reconnect(_ request: URLRequest, generation gen: Int) {
        guard gen == connectionGeneration, phase == .connecting, !expireIfNeeded() else { return }
        reconnectTask = nil
        openSocket(request)
    }

    // Install the terminal waiter before scheduling any work. No socket send is awaited by
    // this caller, so even a blocked send cannot extend the absolute finish deadline.
    public func finish(waitTimeoutSeconds: Double = 6.0) async throws -> ASRResult {
        if let terminalResult {
            try Task.checkCancellation()
            return try terminalResult.get()
        }
        if phase == .cancelled { throw CancellationError() }
        let id = UUID()
        let result: ASRResult = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiter in
                finishWaiters[id] = waiter
                onLog?("ASR finish requested")
                if Task.isCancelled {
                    cancelWaiter(id)
                    return
                }
                guard finishStart == nil else { return }
                let now = ContinuousClock.now
                finishStart = now
                finishDeadline = now.advanced(by: .seconds(waitTimeoutSeconds.isFinite ? max(0, waitTimeoutSeconds) : 0))
                if phase == .idle || phase == .finished || hasReceivedSessionFinished {
                    finishConnection()
                } else {
                    armDeadline()
                    startDrainIfNeeded()
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        try Task.checkCancellation()
        return result
    }

    private func cancelWaiter(_ id: UUID) {
        guard let waiter = finishWaiters.removeValue(forKey: id) else { return }
        waiter.resume(throwing: CancellationError())
        if finishWaiters.isEmpty { cancel() }
    }

    private func armDeadline() {
        timeoutTask?.cancel()
        guard let finishDeadline else { return }
        if phase == .connecting || phase == .configuring {
            if readyDeadline == nil {
                readyDeadline = min(finishDeadline, ContinuousClock.now.advanced(by: .seconds(2)))
            }
        }
        if expireIfNeeded() { return }
        let deadline = readyDeadline ?? finishDeadline
        let gen = connectionGeneration
        timeoutTask = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            await self?.deadlineReached(generation: gen)
        }
    }

    private func deadlineReached(generation gen: Int) {
        guard !Task.isCancelled, gen == connectionGeneration else { return }
        _ = expireIfNeeded()
    }

    // Recheck synchronously too: a queued timer may lose the actor to a late socket callback.
    private func expireIfNeeded() -> Bool {
        guard let deadline = readyDeadline ?? finishDeadline, !finishWaiters.isEmpty,
              ContinuousClock.now >= deadline else { return false }
        encounteredTransportError = true
        finishConnection()
        return true
    }

    private func finishConnection() {
        phase = .finished
        teardownSocket()
        request = nil
        accumulator.flushPartialAsSegment()
        // A server terminal event may arrive before the caller asks for finish.
        guard let start = finishStart else { return }
        let elapsed = start.duration(to: .now).components
        let result: Result<ASRResult, Error>
        if accumulator.liveText.isEmpty, let lastServerError {
            result = .failure(lastServerError)
        } else {
            result = .success(ASRResult(
                transcript: accumulator.liveText,
                segmentCount: accumulator.completedSegments.count,
                reconnectCount: reconnectCount,
                finishLatencyMs: Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000),
                serverConfirmedFinish: hasReceivedSessionFinished,
                droppedAudioBytes: droppedAudioBytes + outboundBytes,
                encounteredTransportError: encounteredTransportError
            ))
        }
        terminalResult = result
        resolveWaiters(result)
    }

    public func cancel() {
        connectionGeneration += 1
        phase = .cancelled
        teardownSocket()
        request = nil
        resolveWaiters(.failure(CancellationError()))
    }

    private func resolveWaiters(_ result: Result<ASRResult, Error>) {
        outboundQueue.removeAll()
        outboundBytes = 0
        let waiters = finishWaiters
        finishWaiters.removeAll()
        for waiter in waiters.values { waiter.resume(with: result) }
    }

    private func teardownSocket() {
        connectionGeneration += 1
        for task in [handshakeTask, updateTask, receiveLoopTask, reconnectTask, drainTask, timeoutTask] {
            task?.cancel()
        }
        handshakeTask = nil
        updateTask = nil
        receiveLoopTask = nil
        reconnectTask = nil
        drainTask = nil
        timeoutTask = nil
        socketTask?.cancel(closeCode: phase == .finished ? .normalClosure : .goingAway)
        socketTask = nil
    }
}
