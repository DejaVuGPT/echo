import EchoCore
import Foundation

private func pcm(_ sample: Int16, count: Int) -> Data {
    Array(repeating: sample.littleEndian, count: count).withUnsafeBytes { Data($0) }
}

private extension WaveformSnapshot {
    var center: Double { bars[WaveformMeter.barCount / 2] }
}

extension TestRunner {
    func waveformMeterTests() async {
        await runTest("meterLevelDBFSAndPeakAssist") {
            let level = AudioFormat.meterLevel(rms:peak:)
            try expect(level(0, 0) == 0 && level(1e-6, 0) == 0 && level(0.002, 0) == 0, "silence floor")
            let quiet = level(0.003, 0)
            let speech = level(pow(10.0, -31.0 / 20), 0)
            try expect(quiet > 0 && quiet < 0.1, "very soft input lost")
            try expect(abs(speech - Float(pow(0.5, 0.82))) < 1e-6, "wrong midpoint or compression")
            try expect(level(1, 0) == 1 && level(0, 1) == 1 && level(2, 3) == 1, "full-scale clamp")
            for invalid in [Double.nan, .infinity, -.infinity, -1] {
                try expect(level(invalid, invalid) == 0, "invalid amplitude was audible")
                try expect(level(invalid, 0.1) == level(0, 0.1), "invalid RMS masked peak")
                try expect(level(0.01, invalid) == level(0.01, 0), "invalid peak masked RMS")
            }
            try expect(level(0.01, 0.1) == level(0.055, 0) && level(0.01, 0.1) > level(0.01, 0),
                       "peak assist must use 55% of peak amplitude")
        }

        await runTest("shortWindowOnsetAndTail") {
            let quiet = pcm(0, count: 1280)
            let loud = pcm(-4096, count: 320)
            let onset = AudioFormat.shortWindowMetrics(pcm16Data: quiet + loud)
            let expected = AudioFormat.meterLevel(rms: 0.125, peak: 0)
            try expect(onset.peakMeterLevel == expected && onset.tailMeterLevel == expected,
                       "80ms of preceding silence diluted the 20ms onset")
            try expect(onset.peakMeterLevel > AudioFormat.rmsLevel(pcm16Data: quiet + loud) + 0.15,
                       "onset should be much stronger than whole-block RMS")
            let pause = AudioFormat.shortWindowMetrics(pcm16Data: loud + quiet)
            try expect(pause.peakMeterLevel == expected && pause.tailMeterLevel == 0, "pause retained the onset")
            for metrics in [onset, pause] {
                try expect(metrics.maxWindowRMSLevel == expected && metrics.activeWindowCount == 1,
                           "wrong pure RMS or active duration")
            }
            let click = AudioFormat.shortWindowMetrics(pcm16Data: pcm(1024, count: 1) + pcm(0, count: 319))
            try expect(click.peakMeterLevel > 0.14 && click.maxWindowRMSLevel == 0 && click.activeWindowCount == 0,
                       "display-only peak counted as speech")
        }

        await runTest("shortWindowPCMAndSizeBoundaries") {
            for data in [Data(), Data([255]), pcm(0, count: 641)] {
                let empty = AudioFormat.shortWindowMetrics(pcm16Data: data)
                try expect(empty.peakMeterLevel == 0 && empty.tailMeterLevel == 0 &&
                           empty.maxWindowRMSLevel == 0 && empty.activeWindowCount == 0, "expected empty metrics")
            }
            let unaligned = (Data([255]) + pcm(0, count: 320) + Data([0, 128, 255])).dropFirst()
            let partial = AudioFormat.shortWindowMetrics(pcm16Data: unaligned)
            try expect(partial.tailMeterLevel == 1 && partial.maxWindowRMSLevel == 1 &&
                       partial.activeWindowCount == 1, "lost Int16.min in odd-length partial window")
            let data = pcm(120, count: 1) + pcm(135, count: 2)
            let singles = AudioFormat.shortWindowMetrics(pcm16Data: data, windowSamples: 1)
            try expect(singles.activeWindowCount == 2, "RMS threshold should straddle 120 and 135")
            for size in [0, -1, Int.min] {
                try expect(AudioFormat.shortWindowMetrics(pcm16Data: data, windowSamples: size) == singles,
                           "nonpositive window size not clamped to one")
            }
            let whole = AudioFormat.shortWindowMetrics(pcm16Data: data, windowSamples: .max)
            try expect(whole.activeWindowCount == 1 && whole.maxWindowRMSLevel < singles.maxWindowRMSLevel,
                       "oversized window should use all available samples")
        }

        await meterSourceSelectorTests()

        await runTest("waveformAttackAndRelease") {
            let dt = 1.0 / 60
            var meter = WaveformMeter()
            let first = meter.advance(displayLevel: 1, pcmVoiceLevel: nil, dt: dt, elapsedSeconds: dt)
            let second = meter.advance(displayLevel: 1, pcmVoiceLevel: nil, dt: dt, elapsedSeconds: 2 * dt)
            // Factor out the intentional center ripple to measure the envelope against its target.
            func gain(_ t: Double) -> Double { 0.90 + 0.10 * sin(11 * t) }
            try expect(first.center / gain(dt) > 0.74 && first.bars.allSatisfy { $0 > 0 }, "delayed first frame")
            try expect(second.center / gain(2 * dt) > 0.90, "attack missed 90% in 33ms")
            for level: Double? in [0, nil] {
                var releasing = meter
                var snapshot = second
                for frame in 3...20 {
                    snapshot = releasing.advance(displayLevel: level, pcmVoiceLevel: nil, dt: dt,
                                                 elapsedSeconds: Double(frame) * dt)
                }
                let ratio = (snapshot.center / gain(20 * dt)) / (second.center / gain(2 * dt))
                try expect(abs(ratio - 0.10) < 0.005, "wrong 300ms release: \(ratio)")
                for frame in 21...90 {
                    snapshot = releasing.advance(displayLevel: level, pcmVoiceLevel: nil, dt: dt,
                                                 elapsedSeconds: Double(frame) * dt)
                }
                try expect(snapshot == .idle, "residual motion or glow after silence")
            }
        }

        await runTest("waveformFrameRateIndependence") {
            func trace(hz: Int) -> [Double] {
                var meter = WaveformMeter()
                var centers = [Double]()
                for frame in 1...(hz / 2) {
                    let time = Double(frame) / Double(hz)
                    let level: Double = time <= 0.1 ? 0.8 : (time <= 0.2 ? 0.25 : 0)
                    let snapshot = meter.advance(displayLevel: level, pcmVoiceLevel: nil,
                                                 dt: 1 / Double(hz), elapsedSeconds: time)
                    if frame.isMultiple(of: hz / 30) { centers.append(snapshot.center) }
                }
                return centers
            }
            let reference = trace(hz: 60)
            for hz in [30, 120] {
                for (a, b) in zip(reference, trace(hz: hz)) {
                    try expect(abs(a - b) < 0.005, "frame-rate-dependent envelope at \(hz)Hz: \(a) vs \(b)")
                }
            }
        }

        await runTest("waveformBoundsSymmetryAndSilence") {
            var meter = WaveformMeter()
            try expect(WaveformMeter.barCount == 15 && WaveformSnapshot.idle.bars == Array(repeating: 0, count: 15),
                       "wrong idle geometry")
            for i in 1...180 {
                let s = meter.advance(displayLevel: 1, pcmVoiceLevel: 1, dt: 1.0 / 60, elapsedSeconds: Double(i) / 60)
                try expect(s.bars.count == 15 && s.bars.elementsEqual(s.bars.reversed()), "asymmetric bars")
                try expect(s.bars.allSatisfy { (0...1).contains($0) } && (0...1).contains(s.voiceGlow), "out of range")
                try expect(s.bars.prefix(7).allSatisfy { $0 < s.center }, "ripple overtook center")
            }
            meter.reset()
            for i in 1...60 {
                let s = meter.advance(displayLevel: 0, pcmVoiceLevel: 0, dt: 0.05, elapsedSeconds: Double(i) * 0.05)
                try expect(s == .idle, "static microphone fabricated motion")
            }
        }

        await runTest("waveformInvalidTimeAndLevels") {
            var meter = WaveformMeter()
            let reference = meter.advance(displayLevel: 1, pcmVoiceLevel: 1, dt: 0.1, elapsedSeconds: 1)
            for dt in [Double.nan, .infinity, -.infinity, -1, 0] {
                let held = meter.advance(displayLevel: nil, pcmVoiceLevel: nil, dt: dt, elapsedSeconds: 1)
                try expect(held == reference, "invalid dt advanced the meter")
            }
            meter.reset()
            let clamped = meter.advance(displayLevel: 5, pcmVoiceLevel: 5, dt: 5, elapsedSeconds: 1)
            try expect(clamped == reference, "dt or level not clamped")
            try expect(meter.checkNoAudioTimeout(elapsedSeconds: 5), "one stalled frame confirmed speech")
            meter.reset()
            for level in [Double.nan, .infinity, -.infinity, -1] {
                let s = meter.advance(displayLevel: level, pcmVoiceLevel: level, dt: 0.1, elapsedSeconds: 1)
                try expect(s == .idle, "invalid level created motion")
            }
            try expect(meter.checkNoAudioTimeout(elapsedSeconds: 5), "invalid levels confirmed speech")
            for time in [Double.nan, .infinity, -.infinity] {
                meter.reset()
                for _ in 0..<3 {
                    _ = meter.advance(displayLevel: 1, pcmVoiceLevel: 1, dt: 0.05, elapsedSeconds: time)
                }
                try expect(meter.checkNoAudioTimeout(elapsedSeconds: 5), "nonfinite elapsed time confirmed speech")
            }
        }

        await runTest("waveformGlowHysteresis") {
            var meter = WaveformMeter()
            let dim = meter.advance(displayLevel: 1, pcmVoiceLevel: nil, dt: 0.001, elapsedSeconds: 0.001)
            try expect((0.05...0.10).contains(dim.voiceGlow) && !dim.isReceivingVoice, "lit below opening threshold")
            let lit = meter.advance(displayLevel: 1, pcmVoiceLevel: nil, dt: 0.099, elapsedSeconds: 0.1)
            try expect(lit.voiceGlow > 0.95 && lit.isReceivingVoice, "glow attack too slow")
            for i in 2...4 {
                let s = meter.advance(displayLevel: nil, pcmVoiceLevel: nil, dt: 0.1, elapsedSeconds: Double(i) / 10)
                try expect(s.isReceivingVoice, "prematurely extinguished glow")
            }
            let held = meter.advance(displayLevel: nil, pcmVoiceLevel: nil, dt: 0.06, elapsedSeconds: 0.46)
            try expect((0.05...0.10).contains(held.voiceGlow) && held.isReceivingVoice, "lost hysteresis")
            let off = meter.advance(displayLevel: nil, pcmVoiceLevel: nil, dt: 0.07, elapsedSeconds: 0.53)
            try expect(off.voiceGlow < 0.05 && !off.isReceivingVoice, "light stuck on")
        }

        await runTest("waveformNoCallbacksTimeout") {
            var timer = WaveformMeter()
            var renderer = WaveformMeter()
            try expect(WaveformMeter.noAudioWarningDelay == 4.5, "unexpected warning delay")
            for t in [0.0, 4.499, 4.5, 10] {
                let warning = timer.checkNoAudioTimeout(elapsedSeconds: t)
                let s = renderer.advance(displayLevel: nil, pcmVoiceLevel: nil, dt: 0, elapsedSeconds: t)
                try expect(warning == (t >= 4.5) && s.noAudioWarning == warning, "wrong timeout at \(t)s")
                try expect(s.bars == WaveformSnapshot.idle.bars && !s.isReceivingVoice, "missing input moved bars")
            }
        }

        await runTest("waveformRejectsCueNoiseClicksAndDisplayOnlyInput") {
            var meter = WaveformMeter()
            for i in 1...250 {
                let input: Double = (i == 3 || i == 70 || i == 110) ? 1 : 0.09
                let s = meter.advance(displayLevel: input, pcmVoiceLevel: input, dt: 0.02, elapsedSeconds: Double(i) / 50)
                if i >= 200 { try expect(!s.isReceivingVoice && s.voiceGlow == 0, "noise lit the microphone") }
            }
            try expect(meter.checkNoAudioTimeout(elapsedSeconds: 5), "ambient noise or clicks confirmed speech")
            meter.reset()
            for i in 1...250 {
                let pcm: Double? = i <= 10 ? 1 : nil
                _ = meter.advance(displayLevel: 1, pcmVoiceLevel: pcm, dt: 0.02, elapsedSeconds: Double(i) / 50)
            }
            try expect(meter.checkNoAudioTimeout(elapsedSeconds: 5), "start cue or display peaks confirmed speech")
        }

        await runTest("waveformSpeechCannotBridgeRenderStall") {
            var meter = WaveformMeter()
            _ = meter.advance(displayLevel: 1, pcmVoiceLevel: 1, dt: 0.05, elapsedSeconds: 0.5)
            try expect(meter.checkNoAudioTimeout(elapsedSeconds: 4.5), "a single burst suppressed the timer")
            let resumed = meter.advance(displayLevel: 1, pcmVoiceLevel: 1, dt: 5, elapsedSeconds: 5.5)
            try expect(resumed.noAudioWarning, "two isolated bursts bridged a render stall")
            let short = meter.advance(displayLevel: 1, pcmVoiceLevel: 1, dt: 0.05, elapsedSeconds: 5.55)
            try expect(short.noAudioWarning, "stall counted as fresh PCM")
            let sustained = meter.advance(displayLevel: 1, pcmVoiceLevel: 1, dt: 0.05, elapsedSeconds: 5.6)
            try expect(!sustained.noAudioWarning, "fresh speech after stall could not clear warning")
        }

        await runTest("waveformSpeechClearsWarningUntilReset") {
            var meter = WaveformMeter()
            try expect(meter.checkNoAudioTimeout(elapsedSeconds: 4.5), "missing initial warning")
            for i in 1...6 {
                let s = meter.advance(displayLevel: nil, pcmVoiceLevel: 0.5, dt: 1.0 / 60,
                                      elapsedSeconds: 4.5 + Double(i) / 60)
                try expect(s.noAudioWarning == (i < 6), "wrong 100ms speech threshold at frame \(i)")
            }
            let pause = meter.advance(displayLevel: nil, pcmVoiceLevel: nil, dt: 10, elapsedSeconds: 14.6)
            try expect(!pause.noAudioWarning && !meter.checkNoAudioTimeout(elapsedSeconds: 20), "warning rearmed")
            _ = meter.advance(displayLevel: 1, pcmVoiceLevel: 1, dt: 0.1, elapsedSeconds: 21)
            meter.reset()
            var fresh = WaveformMeter()
            for level: Double? in [nil, 0.09, 0.2, 1] {
                let a = meter.advance(displayLevel: level, pcmVoiceLevel: nil, dt: 0.03, elapsedSeconds: 0.2)
                let b = fresh.advance(displayLevel: level, pcmVoiceLevel: nil, dt: 0.03, elapsedSeconds: 0.2)
                try expect(a == b, "reset retained visual state")
            }
            try expect(!meter.checkNoAudioTimeout(elapsedSeconds: 4.499) && meter.checkNoAudioTimeout(elapsedSeconds: 4.5),
                       "reset retained prior speech or timeout")
        }
    }

    private func meterSourceSelectorTests() async {
        let ms: UInt64 = 1_000_000
        func tap(_ time: UInt64, windows: Int = 5, tail: Float = 0.25, sequence: UInt64? = nil) -> TapReading {
            let metrics = PCMShortWindowMetrics(peakMeterLevel: 1, tailMeterLevel: tail,
                                                maxWindowRMSLevel: 0.5, activeWindowCount: windows)
            return TapReading(metrics: metrics, uptimeNs: time, sequence: sequence)
        }

        await runTest("meterSinkPriorityHoldAndRelease") {
            var selector = MeterSourceSelector()
            let empty = selector.select(sink: nil, tap: nil, nowNs: 0)
            try expect(empty.displayLevel == nil && empty.pcmVoiceLevel == nil, "invented samples")
            let first = SinkReading(peak: 0.12, rms: 0.01, uptimeNs: 0, sequence: .max)
            let peak = Double(AudioFormat.meterLevel(rms: first.rms, peak: first.peak))
            let s = selector.select(sink: first, tap: tap(0), nowNs: 0)
            try expect(s.displayLevel == peak && s.pcmVoiceLevel == 0.5, "sink overrode PCM or lost priority")
            let latest = SinkReading(peak: 0, rms: 0, uptimeNs: 0, sequence: .max)
            let held = selector.select(sink: latest, tap: nil, nowNs: 45 * ms)
            try expect(held.displayLevel == peak && held.pcmVoiceLevel == nil, "sink hold recomputed pending peak")
            let gap = selector.select(sink: latest, tap: tap(45 * ms), nowNs: 45 * ms + 1)
            try expect(gap.displayLevel == nil && gap.pcmVoiceLevel == 0.5, "short sink gap selected tap display")
            let silent = SinkReading(peak: 0, rms: 0, uptimeNs: 46 * ms, sequence: 0)
            try expect(selector.select(sink: silent, tap: tap(0), nowNs: 46 * ms).displayLevel == 0,
                       "sequence wrap lost a new silent sample")
        }

        await runTest("meterTapPeakTailAndExpiry") {
            var selector = MeterSourceSelector()
            let loud = tap(0, windows: .max, sequence: 1)
            try expect(selector.select(sink: nil, tap: loud, nowNs: 0).displayLevel == 1, "diluted initial tap peak")
            let tail = selector.select(sink: nil, tap: loud, nowNs: 180 * ms)
            try expect(tail.displayLevel == 0.25 && tail.pcmVoiceLevel == 0.5, "lost last valid tap frame")
            let expired = selector.select(sink: nil, tap: loud, nowNs: 180 * ms + 1)
            try expect(expired.displayLevel == nil && expired.pcmVoiceLevel == nil, "expired tap remained active")
            let pause = tap(200 * ms, windows: 1, tail: 0, sequence: 2)
            try expect(selector.select(sink: nil, tap: pause, nowNs: 200 * ms).displayLevel == 1, "lost onset")
            try expect(selector.select(sink: nil, tap: pause, nowNs: 201 * ms).displayLevel == 0, "replayed peak")
            let stale = selector.select(sink: nil, tap: tap(1), nowNs: .max)
            try expect(stale.displayLevel == nil && stale.pcmVoiceLevel == nil, "stale unseen tap resurrected")
        }

        await runTest("meterSwitchConsumesHiddenTapPeak") {
            var selector = MeterSourceSelector()
            let sink = SinkReading(peak: 0, rms: 0, uptimeNs: 10 * ms)
            try expect(selector.select(sink: nil, tap: tap(0), nowNs: 0).displayLevel == 1, "initial tap missing")
            let switched = selector.select(sink: sink, tap: tap(0), nowNs: 10 * ms)
            try expect(switched.displayLevel == 0 && switched.pcmVoiceLevel == 0.5, "tap obscured new sink")
            let hidden = tap(230 * ms)
            let gap = selector.select(sink: sink, tap: hidden, nowNs: 260 * ms)
            try expect(gap.displayLevel == nil && gap.pcmVoiceLevel == 0.5, "sink should own display through 250ms")
            let fallback = selector.select(sink: sink, tap: hidden, nowNs: 260 * ms + 1)
            try expect(fallback.displayLevel == 0.25, "replayed hidden tap peak after fallback")
            let fresh = selector.select(sink: sink, tap: tap(261 * ms), nowNs: 261 * ms)
            try expect(fresh.displayLevel == 1, "new tap onset suppressed after fallback")
        }

        await runTest("meterVoiceLifetimeAndClockSkew") {
            var selector = MeterSourceSelector()
            let sink = SinkReading(peak: 1, rms: 1, uptimeNs: 100 * ms)
            let skew = selector.select(sink: sink, tap: tap(101 * ms), nowNs: 99 * ms)
            try expect(skew.displayLevel == 1 && skew.pcmVoiceLevel == 0.5, "snapshot race underflowed age")
            for count in [Int.min, -1, 0] {
                let quiet = selector.select(sink: sink, tap: tap(100 * ms, windows: count), nowNs: 100 * ms)
                try expect(quiet.pcmVoiceLevel == nil, "nonpositive window count confirmed PCM")
            }
            for count in [1, 3, 5, 9, 12] {
                let reading = tap(0, windows: count)
                let limit = UInt64(min(9, count)) * 20 * ms
                try expect(selector.select(sink: nil, tap: reading, nowNs: limit).pcmVoiceLevel == 0.5,
                           "active windows expired too soon")
                try expect(selector.select(sink: nil, tap: reading, nowNs: limit + 1).pcmVoiceLevel == nil,
                           "RMS outlived active windows")
            }
        }

        await runTest("meterSingleClickCannotConfirmSpeech") {
            for windows in [0, 1, 5] {
                var selector = MeterSourceSelector()
                var meter = WaveformMeter()
                let reading = tap(0, windows: windows, tail: 0)
                for i in 0..<20 {
                    let time = UInt64(i) * 10 * ms
                    let sink = SinkReading(peak: 1, rms: 1, uptimeNs: time)
                    let levels = selector.select(sink: sink, tap: reading, nowNs: time)
                    _ = meter.advance(displayLevel: levels.displayLevel, pcmVoiceLevel: levels.pcmVoiceLevel,
                                      dt: 0.01, elapsedSeconds: 1 + Double(i) * 0.01)
                }
                try expect(meter.checkNoAudioTimeout(elapsedSeconds: 5) == (windows < 5),
                           "wrong speech decision for \(windows) active windows with continuous sink")
            }
        }
    }
}
