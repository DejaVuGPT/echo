import EchoCore
import Foundation

extension TestRunner {
    func latencyLogTests() async {
        await runTest("latencyFormatAndMonotonicStopBoundary") {
            let date = Calendar(identifier: .gregorian).date(from: DateComponents(
                year: 2026, month: 12, day: 19, hour: 17, minute: 30, second: 12
            ))!
            let start = ContinuousClock.now
            let timing = RecordingLatency()
            timing.stop(duration: 12, at: start)
            timing.startASR(duration: 12.43, at: start)
            timing.endASR(ms: 340, reconnects: 2)
            timing.endLLM(ms: 790, chunks: 3)
            let record = timing.finish(.ok, at: start + .milliseconds(1180), date: date)
            try expect(record?.line == "2026-12-19 17:30:12 | ok | dur=12.4s | total=1180ms | asr=340ms | llm=790ms | reconnect=2 | chunks=3",
                       "expected fixed local time, one decimal, numeric metrics only")
            let failed = RecordingLatency().finish(.failed, date: date)
            try expect(failed?.line == "2026-12-19 17:30:12 | failed | dur=- | total=0ms | asr=- | llm=- | reconnect=0 | chunks=0",
                       "unstarted stages should have no duration")
        }

        await runTest("latencyCancelFreezesOneSnapshotPerSession") {
            let start = ContinuousClock.now
            let timing = RecordingLatency()
            timing.stop(duration: 5, at: start)
            timing.startASR(duration: 5, at: start)
            timing.endASR(ms: 100, reconnects: 1)
            timing.startLLM(chunks: 2, at: start + .milliseconds(200))
            timing.startLLM(chunks: 2, at: start + .seconds(1))
            timing.stop(duration: 8, at: start + .seconds(3))
            let cancelled = timing.finish(.cancelled, at: start + .milliseconds(3200))
            let next = RecordingLatency()
            timing.endLLM(ms: 9999, chunks: 4)
            try expect(timing.finish(.ok) == nil, "late result logged a second line")
            try expect(cancelled?.line.hasSuffix("cancelled | dur=5.0s | total=3200ms | asr=100ms | llm=3000ms | reconnect=1 | chunks=2") == true,
                       "late progress or cancellation reset the clocks")
            next.stop(duration: 1, at: start)
            next.startASR(duration: 1, at: start)
            let early = next.finish(.cancelled, at: start + .milliseconds(50))
            try expect(early?.line.hasSuffix("total=50ms | asr=50ms | llm=- | reconnect=0 | chunks=0") == true,
                       "in-flight ASR missing or old session interfered")
        }

        await runTest("latencyPrivateAppendAndRetention") {
            let fm = FileManager.default
            let dir = root.appendingPathComponent("latency-private")
            let file = dir.appendingPathComponent("latency.log")
            try expect(EchoPaths.latencyLogURL == EchoPaths.configDirectory.appendingPathComponent("latency.log"),
                       "log ignored the isolated config directory")
            let first = RecordingLatency().finish(.ok)!
            let last = RecordingLatency().finish(.noSpeech)!
            first.append(to: file)
            try expect(try String(contentsOf: file, encoding: .utf8) == first.line + "\n", "first append failed")
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            last.append(to: file)
            try expect(try String(contentsOf: file, encoding: .utf8) == first.line + "\n" + last.line + "\n", "bad append order")
            for (url, mode) in [(dir, 0o700), (file, 0o600)] {
                try expect(try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == mode, "insecure log permissions")
            }
            let middle = RecordingLatency().finish(.fallback)!
            let retained = String(repeating: middle.line + "\n", count: 999)
            try Data((first.line + "\n" + retained).utf8).write(to: file)
            last.append(to: file)
            try expect(try String(contentsOf: file, encoding: .utf8) == retained + last.line + "\n", "did not retain newest 1000 rows")
        }

        await runTest("latencyDamagedOrUnavailableFileIsNonfatal") {
            let file = root.appendingPathComponent("broken-latency.log")
            let record = RecordingLatency().finish(.failed)!
            try Data([0xff, 0xfe, 0x80]).write(to: file)
            record.append(to: file)
            let expected = Data((record.line + "\n").utf8)
            try expect(try Data(contentsOf: file) == expected, "invalid UTF-8 prevented recovery")
            record.append(to: file.appendingPathComponent("latency.log"))
            let link = root.appendingPathComponent("latency-link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
            record.append(to: link)
            try expect(try Data(contentsOf: file) == expected, "log followed a link or modified a non-directory parent")
        }
    }
}
