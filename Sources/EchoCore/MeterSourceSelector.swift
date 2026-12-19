import Foundation

package struct SinkReading: Sendable {
    package let peak: Double
    package let rms: Double
    package let uptimeNs: UInt64
    package let sequence: UInt64

    package init(peak: Double, rms: Double, uptimeNs: UInt64, sequence: UInt64? = nil) {
        self.peak = peak
        self.rms = rms
        self.uptimeNs = uptimeNs
        self.sequence = sequence ?? uptimeNs
    }
}

package struct TapReading: Sendable {
    package let metrics: PCMShortWindowMetrics
    package let uptimeNs: UInt64
    package let sequence: UInt64

    package init(metrics: PCMShortWindowMetrics, uptimeNs: UInt64, sequence: UInt64? = nil) {
        self.metrics = metrics
        self.uptimeNs = uptimeNs
        self.sequence = sequence ?? uptimeNs
    }
}

package struct FrameMeterLevels: Equatable, Sendable {
    package let displayLevel: Double?
    package let pcmVoiceLevel: Double?
}

/// Single-consumer state. Sink presence, display hold and recorded speech have independent lifetimes.
package struct MeterSourceSelector: Sendable {
    private var heldSink: (sequence: UInt64, level: Double)?
    private var lastTapSequence: UInt64?

    package init() {}

    package mutating func select(sink: SinkReading?, tap: TapReading?, nowNs: UInt64) -> FrameMeterLevels {
        // The frame timestamp can precede a concurrent write by a few microseconds.
        func age(_ timestamp: UInt64) -> UInt64 { nowNs >= timestamp ? nowNs - timestamp : 0 }

        var voice: Double?
        var tapDisplay: Double?
        if let tap, age(tap.uptimeNs) <= 180_000_000 {
            let metrics = tap.metrics
            let fresh = tap.sequence != lastTapSequence
            // Consume even when hidden by the sink: switching back must not replay a stale onset.
            lastTapSequence = tap.sequence
            tapDisplay = Double(fresh ? metrics.peakMeterLevel : metrics.tailMeterLevel)

            // Cap before multiplication. One active 20ms window cannot borrow the 180ms display hold.
            let windows = min(9, max(0, metrics.activeWindowCount))
            if windows > 0 && age(tap.uptimeNs) <= UInt64(windows) * 20_000_000 {
                voice = Double(metrics.maxWindowRMSLevel)
            }
        }

        guard let sink, age(sink.uptimeNs) <= 250_000_000 else {
            heldSink = nil
            return FrameMeterLevels(displayLevel: tapDisplay, pcmVoiceLevel: voice)
        }
        // During short sink gaps release naturally rather than oscillating between sources.
        if age(sink.uptimeNs) > 45_000_000 {
            return FrameMeterLevels(displayLevel: nil, pcmVoiceLevel: voice)
        }
        if heldSink?.sequence != sink.sequence {
            let level = AudioFormat.meterLevel(rms: sink.rms, peak: sink.peak)
            heldSink = (sink.sequence, Double(level))
        }
        return FrameMeterLevels(displayLevel: heldSink?.level, pcmVoiceLevel: voice)
    }
}
