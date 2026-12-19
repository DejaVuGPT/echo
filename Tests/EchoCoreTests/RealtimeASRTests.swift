import EchoCore
import Foundation

private final class TestSocket: RealtimeWebSocketTask, @unchecked Sendable {
    private let messages = AsyncStream<String>.makeStream()
    private let lock = NSLock()
    private var didResume = false
    private var didCancel = false
    var resumed: Bool { lock.withLock { didResume } }
    var cancelled: Bool { lock.withLock { didCancel } }

    func resume() { lock.withLock { didResume = true } }
    func sendText(_ text: String) async throws {}
    func receiveText() async throws -> String {
        var iterator = messages.stream.makeAsyncIterator()
        guard let text = await iterator.next() else { throw CancellationError() }
        return text
    }
    func cancel(closeCode: URLSessionWebSocketTask.CloseCode) {
        lock.withLock { didCancel = true }
        messages.continuation.finish()
    }
}

extension TestRunner {
    func realtimeASRTests() async {
        await runTest("realtimeEventParsingAndAccumulator") {
            let cfg = ASRConfig()
            let updateJSON = try RealtimeEventParser.buildSessionUpdatePayload(config: cfg, corpusText: "Echo, WandaBot")
            try expect(updateJSON.contains("\"server_vad\""), "missing server_vad")
            try expect(updateJSON.contains("\"corpus\""), "missing corpus")
            try expect(!updateJSON.contains("\"language\""), "language should be omitted for mixed zh/en")

            let errEvent = RealtimeEventParser.parse(jsonString: """
            {"type":"error","error":{"code":"InvalidApiKey","message":"bad key"}}
            """)
            try expect(errEvent == .serverError(code: "InvalidApiKey", message: "bad key"), "error event parse mismatch")

            var acc = TranscriptAccumulator()
            acc.apply(RealtimeEventParser.parse(jsonString: """
            {"type":"conversation.item.input_audio_transcription.text","text":"今天测试一下","stash":"Echo"}
            """))
            try expect(acc.liveText == "今天测试一下Echo", "unexpected liveText: \(acc.liveText)")

            acc.apply(RealtimeEventParser.parse(jsonString: """
            {"type":"conversation.item.input_audio_transcription.completed","transcript":"今天测试一下 Echo。"}
            """))
            acc.apply(RealtimeEventParser.parse(jsonString: """
            {"type":"conversation.item.input_audio_transcription.text","text":"效果很不错","stash":""}
            """))
            try expect(acc.liveText == "今天测试一下 Echo。效果很不错", "unexpected joined liveText")

            acc.flushPartialAsSegment()
            try expect(acc.completedSegments == ["今天测试一下 Echo。", "效果很不错"], "unexpected segments")

            try expect(TranscriptAccumulator.joinSegments(["hello", "world"]) == "hello world", "ASCII segments should join with space")
            try expect(TranscriptAccumulator.joinSegments(["你好", "世界"]) == "你好世界", "CJK segments should join without space")
        }

        await runTest("injectedWebSocketLifecycle") {
            let socket = TestSocket()
            let client = DashScopeRealtimeASR(
                config: ASRConfig(apiKey: "test"), corpusText: "",
                webSocketFactory: { _ in socket },
                handshakeFallbackDelayMs: 250, updateConfirmTimeoutMs: 500, reconnectBaseDelayMs: 300
            )
            try await client.start()
            try expect(socket.resumed, "injected socket was not started")
            await client.cancel()
            try expect(socket.cancelled, "injected socket was not closed")
        }
    }
}
