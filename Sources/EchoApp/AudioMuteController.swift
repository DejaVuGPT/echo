import CoreAudio
import Foundation

/// Temporarily mutes the macOS default output device during voice recording
/// so speaker playback does not bleed into the microphone, then restores exact prior state.
@MainActor
final class AudioMuteController {
    private struct SavedMuteState {
        let deviceID: AudioDeviceID
        let mutedElements: [AudioObjectPropertyElement]
    }

    private var savedState: SavedMuteState?
    private var pendingMuteWorkItem: DispatchWorkItem?

    /// Mutes the current default output device if not already muted.
    /// When `delayMs > 0`, waits briefly (e.g. to let an interaction start cue finish) before muting.
    func muteForRecording(delayMs: Int = 0) {
        pendingMuteWorkItem?.cancel()
        pendingMuteWorkItem = nil

        guard savedState == nil else { return }

        if delayMs > 0 {
            let work = DispatchWorkItem { [weak self] in
                self?.pendingMuteWorkItem = nil
                self?.applyMuteNow()
            }
            pendingMuteWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
        } else {
            applyMuteNow()
        }
    }

    /// Cancels any pending mute and restores output channels that Echo muted.
    @discardableResult
    func restoreIfNeeded() -> Bool {
        pendingMuteWorkItem?.cancel()
        pendingMuteWorkItem = nil

        guard let state = savedState else { return true }
        var pending = state.mutedElements
        for _ in 0..<2 {
            pending.removeAll { Self.setMute(false, deviceID: state.deviceID, element: $0) }
            if pending.isEmpty {
                savedState = nil
                return true
            }
        }
        savedState = SavedMuteState(deviceID: state.deviceID, mutedElements: pending)
        return false
    }

    private func applyMuteNow() {
        guard savedState == nil else { return }
        guard let deviceID = Self.defaultOutputDeviceID() else { return }

        let candidates = Self.mutableOutputElements(for: deviceID)
        guard !candidates.isEmpty else { return }

        var changed: [AudioObjectPropertyElement] = []
        for element in candidates {
            guard let isMuted = Self.isMuted(deviceID: deviceID, element: element), !isMuted else {
                continue
            }
            if Self.setMute(true, deviceID: deviceID, element: element) {
                changed.append(element)
            }
        }

        if !changed.isEmpty {
            savedState = SavedMuteState(deviceID: deviceID, mutedElements: changed)
        }
    }

    private static func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            return nil
        }
        return deviceID
    }

    private static func mutableOutputElements(for deviceID: AudioDeviceID) -> [AudioObjectPropertyElement] {
        let main = AudioObjectPropertyElement(kAudioObjectPropertyElementMain)
        if isMuteSettable(deviceID: deviceID, element: main) {
            return [main]
        }
        return [AudioObjectPropertyElement(1), AudioObjectPropertyElement(2)].filter {
            isMuteSettable(deviceID: deviceID, element: $0)
        }
    }

    private static func isMuteSettable(deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool {
        var address = muteAddress(element: element)
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var settable = DarwinBoolean(false)
        let status = AudioObjectIsPropertySettable(deviceID, &address, &settable)
        return status == noErr && settable.boolValue
    }

    private static func isMuted(deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool? {
        var address = muteAddress(element: element)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value)
        guard status == noErr else { return nil }
        return value != 0
    }

    private static func setMute(_ muted: Bool, deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool {
        var address = muteAddress(element: element)
        var value: UInt32 = muted ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &value)
        return status == noErr
    }

    private static func muteAddress(element: AudioObjectPropertyElement) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )
    }
}
