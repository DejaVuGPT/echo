import EchoCore
import Foundation

extension TestRunner {
    func audioAndHistoryTests() async {
        await runTest("audioWAVRoundTripAndRMS") {
            let wavURL = root.appendingPathComponent("sample.wav")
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
            try expect(readBack == pcm, "WAV roundtrip PCM mismatch")
            try expect(AudioFormat.rmsLevel(pcm16Data: readBack) > 0.2, "expected non-trivial RMS level")
            try expect(AudioFormat.rmsLevel(pcm16Data: Data(repeating: 0, count: 320)) == 0, "silence RMS should be 0")
        }

        await runTest("audioWAVRejectsInvalidHeader") {
            let badURL = root.appendingPathComponent("bad.wav")
            try Data("not a wav".utf8).write(to: badURL)

            var threw = false
            do {
                _ = try AudioFormat.readPCM16(from: badURL)
            } catch {
                threw = true
            }
            try expect(threw, "expected invalid WAV to throw")
        }

        await runTest("historyStoreUpsertAndPrune") {
            let tmpDir = root.appendingPathComponent("history-prune")
            let histFile = tmpDir.appendingPathComponent("entries.jsonl")
            let recDir = tmpDir.appendingPathComponent("recordings")
            try FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)

            let wav1 = recDir.appendingPathComponent("old.wav")
            let wav2 = recDir.appendingPathComponent("new.wav")
            try Data("a".utf8).write(to: wav1)
            try Data("b".utf8).write(to: wav2)
            let older = Date(timeIntervalSince1970: 1_700_000_000)
            try FileManager.default.setAttributes([.modificationDate: older], ofItemAtPath: wav1.path)
            try FileManager.default.setAttributes([.modificationDate: older.addingTimeInterval(60)], ofItemAtPath: wav2.path)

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
            try expect(reloaded.recent().count == 2, "expected 2 entries")
            try expect(reloaded.recent().first?.id == "3", "expected newest entry first")
            try expect(FileManager.default.fileExists(atPath: wav2.path), "newest wav should remain")
            try expect(!FileManager.default.fileExists(atPath: wav1.path), "oldest wav should be pruned")
        }

        await runTest("audioDBFSLevelContrast") {
            func sinePCM(amplitude: Double, count: Int = 1600) -> Data {
                var pcm = Data(capacity: count * 2)
                for i in 0..<count {
                    let s = Int16(sin(Double(i) * 0.15) * amplitude).littleEndian
                    withUnsafeBytes(of: s) { pcm.append(contentsOf: $0) }
                }
                return pcm
            }
            let quiet = AudioFormat.rmsLevel(pcm16Data: sinePCM(amplitude: 500))  // ~-39 dBFS
            let medium = AudioFormat.rmsLevel(pcm16Data: sinePCM(amplitude: 1800)) // ~-28 dBFS
            let loud = AudioFormat.rmsLevel(pcm16Data: sinePCM(amplitude: 6500))   // ~-17 dBFS
            try expect(quiet > 0.20 && quiet < 0.45, "quiet speech should register clearly: \(quiet)")
            try expect(medium > quiet + 0.15, "medium speech should exceed quiet: \(medium) vs \(quiet)")
            try expect(loud > medium + 0.15 && loud <= 1.0, "loud speech should exceed medium: \(loud) vs \(medium)")
        }
    }
}
