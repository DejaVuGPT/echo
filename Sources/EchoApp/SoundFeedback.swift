import AppKit
import Foundation

/// Subtle macOS system sound cues for eyes-free dictation feedback (zero bundled audio assets).
@MainActor
enum SoundFeedback {
    enum Cue {
        case start
        case stop
        case cancel

        var soundName: NSSound.Name {
            switch self {
            case .start: return NSSound.Name("Tink")
            case .stop: return NSSound.Name("Pop")
            case .cancel: return NSSound.Name("Bottle")
            }
        }

        var volume: Float {
            switch self {
            case .start: return 0.35
            case .stop: return 0.35
            case .cancel: return 0.28
            }
        }
    }

    static func play(_ cue: Cue, enabled: Bool) {
        guard enabled else { return }
        guard let template = NSSound(named: cue.soundName),
              let sound = template.copy() as? NSSound
        else {
            return
        }
        sound.volume = cue.volume
        sound.play()
    }
}
