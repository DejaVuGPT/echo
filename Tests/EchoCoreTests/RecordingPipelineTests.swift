import EchoCore
import Foundation

private struct TestASR: RealtimeASRSession {
    var currentLiveCharCount: Int { 2 }
    func start() async throws {}
    func sendAudioChunk(_ pcmChunk: Data) async {}
    func cancel() async {}
    func finish(waitTimeoutSeconds: Double) async throws -> ASRResult {
        ASRResult(transcript: "离线", segmentCount: 1, reconnectCount: 0, finishLatencyMs: 1)
    }
}

extension TestRunner {
    func recordingPipelineTests() async {
        await runTest("injectedRecordingAndRetry") {
            let recordings = root.appendingPathComponent("injected-recordings")
            let history = HistoryStore(fileURL: root.appendingPathComponent("entries.jsonl"), recordingsDir: recordings)
            let config = EchoConfig(vocabPath: root.appendingPathComponent("pipeline-vocab.txt").path)
            let pipeline = RecordingPipeline(
                config: config, historyStore: history, recordingsDirectory: recordings,
                asrFactory: { _, _, _, _ in TestASR() },
                polisherFactory: { _, _ in
                    { raw, app, _, _ in PolishResult(text: raw + (app ?? ""), latencyMs: 1) }
                }
            )
            try await pipeline.start(activeApp: "Echo")
            let pcm = Data(repeating: 0, count: 320)
            await pipeline.appendAudio(pcm)
            guard let result = try await pipeline.finishAndPolish() else {
                throw TestFailure(description: "expected injected result")
            }
            try expect(result.textToOutput == "离线Echo", "injected polisher was not called")
            let wav = recordings.appendingPathComponent(result.entry.id + ".wav")
            try expect(try AudioFormat.readPCM16(from: wav) == pcm, "recording directory injection failed")
            let updated = try await RecordingPipeline.retryPolish(
                entry: result.entry, config: config, historyStore: history,
                polisherFactory: { _, _ in
                    { raw, _, _, _ in PolishResult(text: raw + "重试", latencyMs: 2) }
                }
            )
            try expect(updated.polishedText == "离线重试", "retry did not use injected polisher")
        }
    }
}
