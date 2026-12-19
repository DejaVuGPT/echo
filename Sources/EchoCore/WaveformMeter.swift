import Foundation

package struct WaveformSnapshot: Equatable, Sendable {
    package let bars: [Double]
    package let voiceGlow: Double
    package let isReceivingVoice: Bool
    package let noAudioWarning: Bool

    package static let idle = WaveformSnapshot(
        bars: Array(repeating: 0, count: WaveformMeter.barCount),
        voiceGlow: 0, isReceivingVoice: false, noAudioWarning: false
    )
}

package struct WaveformMeter: Sendable {
    package static let barCount = 15
    package static let noAudioWarningDelay = 4.5
    private static let centerWeights = [
        0.32, 0.42, 0.54, 0.66, 0.78, 0.88, 0.96, 1.00,
        0.96, 0.88, 0.78, 0.66, 0.54, 0.42, 0.32
    ]

    private var noiseFloor = 0.04
    private var sessionPeak = 0.34
    private var envelope = 0.0
    private var phase = 0.0
    private var voiceGlow = 0.0
    private var isReceivingVoice = false
    private var speechDuration = 0.0
    private var hadSpeech = false
    private var noAudioWarning = false

    package init() {}

    package mutating func reset() {
        self = Self()
    }

    /// Both the renderer and a timer without audio callbacks use the same monotonic clock.
    package mutating func checkNoAudioTimeout(elapsedSeconds: Double) -> Bool {
        noAudioWarning = !hadSpeech && elapsedSeconds >= Self.noAudioWarningDelay
        return noAudioWarning
    }

    package mutating func advance(
        displayLevel: Double?, pcmVoiceLevel: Double?, dt: Double, elapsedSeconds: Double
    ) -> WaveformSnapshot {
        let visualDt = dt.isFinite ? min(0.1, max(0, dt)) : 0
        let level = Self.unitLevel(displayLevel)
        if displayLevel != nil && level <= noiseFloor + 0.08 {
            let tau = level < noiseFloor ? 0.35 : 4.0
            noiseFloor += (level - noiseFloor) * (1 - exp(-visualDt / tau))
        }

        let signal = max(0, level - noiseFloor)
        let peakTau = signal > sessionPeak ? 0.04 : 2.5
        sessionPeak = max(0.28, sessionPeak + (signal - sessionPeak) * (1 - exp(-visualDt / peakTau)))
        let target = min(1, signal / sessionPeak)
        let envelopeTau = target > envelope ? 0.012 : 0.13
        envelope += (target - envelope) * (1 - exp(-visualDt / envelopeTau))
        phase = (phase + visualDt * 11).truncatingRemainder(dividingBy: 2 * .pi)

        // Let quiet input move the bars without lighting the voice indicator.
        let glowTarget = min(1, max(0, level - max(0.10, noiseFloor + 0.06)) / sessionPeak)
        let glowTau = glowTarget > voiceGlow ? 0.015 : 0.14
        voiceGlow += (glowTarget - voiceGlow) * (1 - exp(-visualDt / glowTau))
        if visualDt > 0 && voiceGlow < 0.001 && glowTarget == 0 { voiceGlow = 0 }
        if voiceGlow > 0.10 { isReceivingVoice = true }
        if voiceGlow < 0.05 { isReceivingVoice = false }

        if !hadSpeech && visualDt > 0 {
            // Never join two bursts across a render stall or count time occupied by the start cue.
            let afterCue = elapsedSeconds - 0.22
            if dt > 0.1 || !afterCue.isFinite || afterCue <= 0 ||
                Self.unitLevel(pcmVoiceLevel) < max(0.14, noiseFloor + 0.10) {
                speechDuration = 0
            } else {
                // Require at least two observations, including at low refresh rates.
                speechDuration += min(visualDt, 0.05, afterCue)
                hadSpeech = speechDuration + 1e-9 >= 0.10
            }
        }
        let warning = checkNoAudioTimeout(elapsedSeconds: elapsedSeconds)
        return WaveformSnapshot(bars: bars(), voiceGlow: voiceGlow,
                                isReceivingVoice: isReceivingVoice, noAudioWarning: warning)
    }

    private static func unitLevel(_ value: Double?) -> Double {
        guard let value, value.isFinite else { return 0 }
        return min(1, max(0, value))
    }

    private func bars() -> [Double] {
        guard envelope >= 0.004 else { return WaveformSnapshot.idle.bars }
        let mid = Self.barCount / 2
        let center = envelope * (0.90 + 0.10 * sin(phase))
        var result = Array(repeating: 0.0, count: Self.barCount)
        result[mid] = center
        for dist in 1...mid {
            let ripple = 0.90 + 0.10 * sin(phase + Double(dist) * 0.55)
            // A rising ripple on the adjacent pair must not overtake the center.
            let height = min(center * 0.99, envelope * Self.centerWeights[mid + dist] * ripple)
            result[mid - dist] = height
            result[mid + dist] = height
        }
        return result
    }
}
