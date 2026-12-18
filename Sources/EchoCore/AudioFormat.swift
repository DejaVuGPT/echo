import Foundation

public enum AudioError: Error, LocalizedError {
    case invalidWAV(String)
    case unsupportedFormat(String)

    public var errorDescription: String? {
        switch self {
        case .invalidWAV(let reason): return "无效 WAV 文件：\(reason)"
        case .unsupportedFormat(let reason): return "不支持的音频格式：\(reason)"
        }
    }
}

public enum AudioFormat {
    public static let sampleRate: Int = 16_000
    public static let channels: Int = 1
    public static let bitsPerSample: Int = 16
    public static let bytesPerSample: Int = 2
    public static let bytesPerSecond: Int = sampleRate * channels * bytesPerSample // 32,000 B/s

    /// Computes perceptually scaled 0.0...1.0 dBFS loudness level from signed 16-bit little-endian PCM data.
    /// Maps typical speech dynamics (-52 dBFS noise floor ... -12 dBFS loud peak) onto 0...1 with a mild
    /// contrast curve so soft speech is clearly visible while loud peaks remain well differentiated.
    public static func rmsLevel(pcm16Data: Data) -> Float {
        let sampleCount = pcm16Data.count / 2
        guard sampleCount > 0 else { return 0 }
        var sumSquares: Double = 0
        pcm16Data.withUnsafeBytes { rawBuffer in
            guard let ptr = rawBuffer.bindMemory(to: Int16.self).baseAddress else { return }
            for i in 0..<sampleCount {
                let sample = Double(Int16(littleEndian: ptr[i])) / 32768.0
                sumSquares += sample * sample
            }
        }
        let rms = sqrt(sumSquares / Double(sampleCount))
        guard rms > 1e-6 else { return 0 }

        let db = 20.0 * log10(rms)
        let minDB = -52.0
        let maxDB = -12.0
        let normalized = max(0.0, min(1.0, (db - minDB) / (maxDB - minDB)))
        return Float(pow(normalized, 1.2))
    }

    public static func makeWAVHeader(
        dataByteCount: UInt32,
        sampleRate: UInt32 = 16_000,
        channels: UInt16 = 1,
        bitsPerSample: UInt16 = 16
    ) -> Data {
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let riffChunkSize = UInt32(36) &+ dataByteCount

        var header = Data(capacity: 44)
        header.append(contentsOf: "RIFF".utf8)
        header.append(littleEndian: riffChunkSize)
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        header.append(littleEndian: UInt32(16))
        header.append(littleEndian: UInt16(1)) // PCM
        header.append(littleEndian: channels)
        header.append(littleEndian: sampleRate)
        header.append(littleEndian: byteRate)
        header.append(littleEndian: blockAlign)
        header.append(littleEndian: bitsPerSample)
        header.append(contentsOf: "data".utf8)
        header.append(littleEndian: dataByteCount)
        return header
    }

    /// Reads 16kHz mono PCM16LE data from either a `.wav` file or raw `.pcm` file.
    public static func readPCM16(from url: URL) throws -> Data {
        let data = try Data(contentsOf: url)
        if url.pathExtension.lowercased() == "pcm" {
            return data
        }
        guard data.count >= 44,
              String(data: data.subdata(in: 0..<4), encoding: .ascii) == "RIFF",
              String(data: data.subdata(in: 8..<12), encoding: .ascii) == "WAVE"
        else {
            throw AudioError.invalidWAV("缺少 RIFF/WAVE 头")
        }

        var offset = 12
        var foundFmt = false
        var audioFormat: UInt16 = 0
        var channels: UInt16 = 0
        var sampleRate: UInt32 = 0
        var bitsPerSample: UInt16 = 0

        while offset + 8 <= data.count {
            let chunkID = String(data: data.subdata(in: offset..<(offset + 4)), encoding: .ascii) ?? ""
            let chunkSize = Int(data.readUInt32LE(at: offset + 4))
            let payloadStart = offset + 8
            let payloadEnd = min(data.count, payloadStart + chunkSize)

            if chunkID == "fmt " {
                guard payloadEnd - payloadStart >= 16 else {
                    throw AudioError.invalidWAV("fmt 区块过短")
                }
                audioFormat = data.readUInt16LE(at: payloadStart)
                channels = data.readUInt16LE(at: payloadStart + 2)
                sampleRate = data.readUInt32LE(at: payloadStart + 4)
                bitsPerSample = data.readUInt16LE(at: payloadStart + 14)
                foundFmt = true
            } else if chunkID == "data" {
                guard foundFmt else {
                    throw AudioError.invalidWAV("data 区块出现在 fmt 之前")
                }
                guard audioFormat == 1, channels == 1, sampleRate == 16_000, bitsPerSample == 16 else {
                    throw AudioError.unsupportedFormat(
                        "仅支持 16kHz 单声道 16-bit PCM WAV（当前：format=\(audioFormat), ch=\(channels), rate=\(sampleRate), bits=\(bitsPerSample)）"
                    )
                }
                return data.subdata(in: payloadStart..<payloadEnd)
            }

            offset = payloadStart + chunkSize + (chunkSize % 2)
        }

        throw AudioError.invalidWAV("未找到 data 区块")
    }
}

/// Incremental WAV writer that streams PCM chunks directly to disk so long recordings are never lost.
public final class WAVWriter: @unchecked Sendable {
    public let url: URL
    private let handle: FileHandle
    private var bytesWritten: UInt64 = 0
    private var closed = false
    private let lock = NSLock()

    public init(url: URL) throws {
        self.url = url
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: AudioFormat.makeWAVHeader(dataByteCount: 0))
        self.handle = try FileHandle(forUpdating: url)
        try self.handle.seekToEnd()
    }

    public func append(_ pcmChunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed, !pcmChunk.isEmpty else { return }
        try? handle.write(contentsOf: pcmChunk)
        bytesWritten += UInt64(pcmChunk.count)
    }

    public var durationSeconds: Double {
        lock.lock()
        defer { lock.unlock() }
        return Double(bytesWritten) / Double(AudioFormat.bytesPerSecond)
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        let clampedSize = UInt32(min(bytesWritten, UInt64(UInt32.max - 36)))
        let header = AudioFormat.makeWAVHeader(dataByteCount: clampedSize)
        try? handle.seek(toOffset: 0)
        try? handle.write(contentsOf: header)
        try? handle.synchronize()
        try? handle.close()
    }

    deinit {
        close()
    }
}

private extension Data {
    mutating func append(littleEndian value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func append(littleEndian value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    func readUInt16LE(at offset: Int) -> UInt16 {
        let b0 = UInt16(self[offset])
        let b1 = UInt16(self[offset + 1]) << 8
        return b0 | b1
    }

    func readUInt32LE(at offset: Int) -> UInt32 {
        let b0 = UInt32(self[offset])
        let b1 = UInt32(self[offset + 1]) << 8
        let b2 = UInt32(self[offset + 2]) << 16
        let b3 = UInt32(self[offset + 3]) << 24
        return b0 | b1 | b2 | b3
    }
}
