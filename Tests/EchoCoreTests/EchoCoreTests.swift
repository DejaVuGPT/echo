import EchoCore
import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: String = #file, line: Int = #line) {
    if !condition() {
        fputs("FAIL [\(file):\(line)] \(message)\n", stderr)
        exit(1)
    }
}

func runTest(_ name: String, _ block: () throws -> Void) {
    do {
        try block()
        print("PASS \(name)")
    } catch {
        fputs("FAIL \(name): \(error)\n", stderr)
        exit(1)
    }
}

@main
struct EchoTestsMain {
    static func main() {
        runTest("vocabParsingAndProjections") {
            let raw = """
            # comment
            Echo
            WandaBot
            echo
            Wander Bot -> WandaBot
            AntiGravity => Antigravity
            i link → iLink
            """
            let vocab = Vocab.parse(raw)
            expect(vocab.terms == ["Echo", "WandaBot", "Antigravity", "iLink"], "unexpected terms: \(vocab.terms)")
            expect(vocab.mappings.count == 3, "expected 3 mappings")
            expect(vocab.mappings[0] == VocabMapping(wrong: "Wander Bot", right: "WandaBot"), "mapping mismatch")
            expect(vocab.asrCorpusText() == "Echo, WandaBot, Antigravity, iLink", "corpus mismatch")
            expect(vocab.llmPromptSection().contains("Wander Bot -> WandaBot"), "llm prompt missing mapping")
        }

        runTest("audioWAVRoundTripAndRMS") {
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let wavURL = tmpDir.appendingPathComponent("sample.wav")
            var pcm = Data()
            for i in 0..<1600 {
                let sample = Int16(sin(Double(i) * 0.1) * 10000).littleEndian
                withUnsafeBytes(of: sample) { pcm.append(contentsOf: $0) }
            }

            let writer = try WAVWriter(url: wavURL)
            writer.append(pcm.prefix(1600))
            writer.append(pcm.dropFirst(1600))
            writer.close()

            let readBack = try AudioFormat.readPCM16(from: wavURL)
            expect(readBack == pcm, "WAV roundtrip PCM mismatch")
            expect(AudioFormat.rmsLevel(pcm16Data: readBack) > 0.2, "expected non-trivial RMS level")
        }

        runTest("realtimeEventParsingAndAccumulator") {
            let cfg = ASRConfig()
            let updateJSON = try RealtimeEventParser.buildSessionUpdatePayload(config: cfg, corpusText: "Echo, WandaBot")
            expect(updateJSON.contains("\"server_vad\""), "missing server_vad")
            expect(updateJSON.contains("\"corpus\""), "missing corpus")
            expect(!updateJSON.contains("\"language\""), "language should be omitted for mixed zh/en")

            var acc = TranscriptAccumulator()
            acc.apply(RealtimeEventParser.parse(jsonString: """
            {"type":"conversation.item.input_audio_transcription.text","text":"今天测试一下","stash":"Echo"}
            """))
            expect(acc.liveText == "今天测试一下Echo", "unexpected liveText: \(acc.liveText)")

            acc.apply(RealtimeEventParser.parse(jsonString: """
            {"type":"conversation.item.input_audio_transcription.completed","transcript":"今天测试一下 Echo。"}
            """))
            acc.apply(RealtimeEventParser.parse(jsonString: """
            {"type":"conversation.item.input_audio_transcription.text","text":"效果很不错","stash":""}
            """))
            expect(acc.liveText == "今天测试一下 Echo。效果很不错", "unexpected joined liveText")

            acc.flushPartialAsSegment()
            expect(acc.completedSegments == ["今天测试一下 Echo。", "效果很不错"], "unexpected segments")
        }

        runTest("sseChunkParserIgnoresReasoning") {
            let reasoningLine = #"data: {"choices":[{"delta":{"reasoning":"let me think"}}]}"#
            expect(SSEChunkParser.extractDeltaContent(from: reasoningLine) == nil, "should ignore reasoning")

            let contentLine = #"data: {"choices":[{"delta":{"content":"你好，Echo"}}]}"#
            expect(SSEChunkParser.extractDeltaContent(from: contentLine) == "你好，Echo", "content mismatch")

            expect(SSEChunkParser.extractDeltaContent(from: "data: [DONE]") == nil, "should ignore DONE")
        }

        runTest("historyStoreUpsertAndPrune") {
            let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let histFile = tmpDir.appendingPathComponent("entries.jsonl")
            let recDir = tmpDir.appendingPathComponent("recordings")
            try FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let store = HistoryStore(fileURL: histFile, recordingsDir: recDir, limit: 2, keepRecordings: 1)
            let e1 = HistoryEntry(id: "1", rawText: "原文1", status: .rawSaved)
            store.upsert(e1)
            var e1Updated = e1
            e1Updated.polishedText = "整理1"
            e1Updated.status = .completed
            store.upsert(e1Updated)

            store.upsert(HistoryEntry(id: "2", rawText: "原文2", polishedText: "整理2", status: .completed))
            store.upsert(HistoryEntry(id: "3", rawText: "原文3", polishedText: "整理3", status: .completed))

            let reloaded = HistoryStore(fileURL: histFile, recordingsDir: recDir, limit: 2, keepRecordings: 1)
            expect(reloaded.recent().count == 2, "expected 2 entries")
            expect(reloaded.recent().first?.id == "3", "expected newest entry first")
        }

        print("All EchoCore tests passed (5/5).")
    }
}
