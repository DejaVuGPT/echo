import AVFoundation
import CoreAudio
import EchoCore
import Foundation

enum AudioCaptureError: Error, LocalizedError {
    case permissionDenied
    case invalidInputFormat
    case converterCreationFailed

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未获得麦克风权限，请在「系统设置 -> 隐私与安全性 -> 麦克风」中允许 Echo。"
        case .invalidInputFormat:
            return "无法读取默认麦克风输入格式。"
        case .converterCreationFailed:
            return "无法初始化 16kHz PCM 音频转换器。"
        }
    }
}

/// Captures microphone audio via AVAudioEngine and converts to 16kHz mono 16-bit PCM chunks (~100ms).
final class AudioCapture {
    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var chunkBuffer = Data()
    private let chunkTargetBytes = 3200 // 100ms @ 16kHz 16-bit mono
    private let lock = NSLock()
    private var isRunning = false

    static func currentInputDeviceName() -> String {
        var deviceID = AudioDeviceID(0)
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceID
        )
        guard status == noErr, deviceID != kAudioObjectUnknown else {
            return "未知麦克风"
        }

        var name: CFString = "" as CFString
        var nameSize = UInt32(MemoryLayout<CFString>.size)
        var nameAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceNameCFString,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let nameStatus = withUnsafeMutablePointer(to: &name) { ptr in
            AudioObjectGetPropertyData(deviceID, &nameAddress, 0, nil, &nameSize, ptr)
        }
        if nameStatus == noErr {
            let resolved = (name as String).trimmingCharacters(in: .whitespacesAndNewlines)
            if !resolved.isEmpty { return resolved }
        }
        return "系统默认麦克风"
    }

    static func ensureMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    func start(
        onChunk: @escaping @Sendable (Data) -> Void,
        onLevel: @escaping @Sendable (Float) -> Void
    ) throws {
        stop()

        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw AudioCaptureError.invalidInputFormat
        }

        guard let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(AudioFormat.sampleRate),
            channels: AVAudioChannelCount(AudioFormat.channels),
            interleaved: true
        ) else {
            throw AudioCaptureError.converterCreationFailed
        }

        guard let audioConverter = AVAudioConverter(from: hwFormat, to: outFormat) else {
            throw AudioCaptureError.converterCreationFailed
        }

        self.targetFormat = outFormat
        self.converter = audioConverter
        self.chunkBuffer.removeAll(keepingCapacity: true)

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            guard let self else { return }
            self.processBuffer(buffer, onChunk: onChunk, onLevel: onLevel)
        }

        engine.prepare()
        try engine.start()
        isRunning = true
    }

    func stop(flush: ((Data) -> Void)? = nil) {
        guard isRunning else { return }
        isRunning = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()

        lock.lock()
        let remaining = chunkBuffer
        chunkBuffer.removeAll()
        lock.unlock()

        if !remaining.isEmpty {
            flush?(remaining)
        }
        converter = nil
        targetFormat = nil
    }

    private func processBuffer(
        _ inputBuffer: AVAudioPCMBuffer,
        onChunk: @escaping @Sendable (Data) -> Void,
        onLevel: @escaping @Sendable (Float) -> Void
    ) {
        guard let converter, let targetFormat else { return }

        let ratio = targetFormat.sampleRate / inputBuffer.format.sampleRate
        let outputCapacity = AVAudioFrameCount(Double(inputBuffer.frameLength) * ratio) + 64
        guard let convertedBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outputCapacity) else {
            return
        }

        var consumed = false
        var error: NSError?
        let status = converter.convert(to: convertedBuffer, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return inputBuffer
        }

        guard status != .error, error == nil, convertedBuffer.frameLength > 0 else { return }
        guard let int16Ptr = convertedBuffer.int16ChannelData?[0] else { return }

        let byteCount = Int(convertedBuffer.frameLength) * AudioFormat.bytesPerSample
        let pcmData = Data(bytes: int16Ptr, count: byteCount)

        let level = AudioFormat.rmsLevel(pcm16Data: pcmData)
        onLevel(level)

        var readyChunks: [Data] = []
        lock.lock()
        chunkBuffer.append(pcmData)
        while chunkBuffer.count >= chunkTargetBytes {
            readyChunks.append(chunkBuffer.prefix(chunkTargetBytes))
            chunkBuffer.removeFirst(chunkTargetBytes)
        }
        lock.unlock()

        for chunk in readyChunks {
            onChunk(chunk)
        }
    }
}
