import EchoCore
import Foundation

@main
struct EchoCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else {
            printUsage()
            return
        }

        do {
            switch command {
            case "doctor":
                try runDoctor()
            case "polish":
                try await runPolish(args: Array(args.dropFirst()))
            case "replay":
                try await runReplay(args: Array(args.dropFirst()))
            case "history":
                try runHistory()
            case "-h", "--help", "help":
                printUsage()
            default:
                fputs("未知命令：\(command)\n", stderr)
                printUsage()
                exit(1)
            }
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    static func printUsage() {
        print("""
        echo-cli — Echo 语音转文字命令行调试与回放工具

        用法：
          echo-cli doctor                                 检查配置、词表与 API Key 就绪状态
          echo-cli polish [--app <名称>] <待润色文本>      单测 DeepSeek / Ollama Cloud 润色效果与延迟
          echo-cli replay [--fast] [--no-polish] [--verbose] <audio.wav|pcm>
                                                          回放 16kHz 单声道音频，全链路验证 Qwen3-ASR + 润色
          echo-cli history                                查看最近转写历史记录
        """)
    }

    static func runDoctor() throws {
        let config = try ConfigLoader.load()
        let vocab = Vocab.load(from: config.resolvedVocabURL)
        let asrKey = config.asr.resolvedAPIKey()
        let llmKey = config.llm.resolvedAPIKey()

        print("配置文件：\(EchoPaths.configFile.path)")
        print("词表文件：\(config.resolvedVocabURL.path)（词条 \(vocab.terms.count) 个，纠错映射 \(vocab.mappings.count) 条）")
        print("ASR 节点：\(config.asr.endpoint)")
        print("ASR Key：\(asrKey.isEmpty ? "未配置（请填 config.json asr.apiKey 或环境变量 \(config.asr.apiKeyEnv)）" : "已配置（长度 \(asrKey.count)）")")
        let effortDisplay = config.llm.reasoningEffort.isEmpty ? "default" : config.llm.reasoningEffort
        print("LLM 节点：\(config.llm.baseUrl) · 模型 \(config.llm.model) · 推理档位=\(effortDisplay)")
        print("LLM Key：\(llmKey.isEmpty ? "未配置（请填 config.json llm.apiKey 或环境变量 \(config.llm.apiKeyEnv)）" : "已配置（长度 \(llmKey.count)）")")
        print("全局热键：\(config.hotkey.modifiers.joined(separator: "+"))+\(config.hotkey.key.uppercased())")
    }

    static func runPolish(args: [String]) async throws {
        var activeApp: String?
        var textParts: [String] = []
        var i = 0
        while i < args.count {
            if args[i] == "--app", i + 1 < args.count {
                activeApp = args[i + 1]
                i += 2
            } else {
                textParts.append(args[i])
                i += 1
            }
        }
        let raw = textParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            fputs("请提供待润色文本\n", stderr)
            exit(1)
        }

        let config = try ConfigLoader.load()
        let vocab = Vocab.load(from: config.resolvedVocabURL)
        let polisher = OpenAICompatiblePolisher(config: config.llm, vocab: vocab)
        let result = try await polisher.polish(rawTranscript: raw, activeApp: activeApp)

        let chunkInfo = result.chunkCount > 1 ? "（\(result.chunkCount) 段并发）" : ""
        print("耗时：\(result.latencyMs) ms\(chunkInfo)\(result.skipped ? "（已跳过润色）" : "")")
        print("结果：\n\(result.text)")
    }

    static func runReplay(args: [String]) async throws {
        var fast = false
        var noPolish = false
        var verbose = false
        var audioPath: String?

        for arg in args {
            switch arg {
            case "--fast": fast = true
            case "--no-polish": noPolish = true
            case "--verbose": verbose = true
            default: audioPath = arg
            }
        }

        guard let audioPath else {
            fputs("请指定 16kHz 单声道 16-bit WAV 或 PCM 文件路径\n", stderr)
            exit(1)
        }

        let config = try ConfigLoader.load()
        let url = EchoPaths.expandTilde(audioPath)
        let pcm = try AudioFormat.readPCM16(from: url)
        let durationSec = Double(pcm.count) / Double(AudioFormat.bytesPerSecond)
        print(String(format: "音频：%@（%.2f 秒，%d 字节）", url.lastPathComponent, durationSec, pcm.count))

        let historyStore = HistoryStore(limit: config.historyLimit, keepRecordings: config.keepAudioRecordings)
        var onLiveText: (@Sendable (String) -> Void)?
        var onLog: (@Sendable (String) -> Void)?
        if verbose {
            onLiveText = { text in print("[实时] \(text)") }
            onLog = { msg in print("[ws] \(msg)") }
        }
        let pipeline = RecordingPipeline(
            config: config,
            historyStore: historyStore,
            onLiveText: onLiveText,
            onLog: onLog
        )

        try await pipeline.start(activeApp: "echo-cli")

        let chunkSize = (AudioFormat.bytesPerSecond * 100) / 1000 // 100ms = 3200 bytes
        let sleepNs: UInt64 = fast ? 25_000_000 : 100_000_000
        var offset = 0
        while offset < pcm.count {
            let end = min(pcm.count, offset + chunkSize)
            let chunk = pcm.subdata(in: offset..<end)
            await pipeline.appendAudio(chunk)
            offset = end
            try? await Task.sleep(nanoseconds: sleepNs)
        }

        guard let completion = try await pipeline.finishAndPolish(skipPolish: noPolish) else {
            print("未识别出有效语音内容。")
            return
        }

        print("\n=== ASR 原文（收尾等待 \(completion.entry.asrLatencyMs ?? 0) ms） ===")
        print(completion.entry.rawText)
        if let warning = completion.entry.asrWarning { print("识别告警：\(warning)") }
        if !noPolish {
            let chunkInfo = completion.chunkCount > 1 ? "，\(completion.chunkCount) 段并发" : ""
            print("\n=== 润色结果（耗时 \(completion.entry.polishLatencyMs ?? 0) ms\(chunkInfo)\(completion.usedRawFallback ? "，润色失败已回退原文" : "")） ===")
            print(completion.textToOutput)
            if completion.usedRawFallback, let err = completion.entry.errorMessage {
                print("润色告警：\(err)")
            }
        }
    }

    static func runHistory() throws {
        let config = try ConfigLoader.load()
        let store = HistoryStore(limit: config.historyLimit, keepRecordings: config.keepAudioRecordings)
        let items = store.recent()
        if items.isEmpty {
            print("暂无历史记录。")
            return
        }
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm:ss"
        for (idx, item) in items.enumerated() {
            print("[\(idx + 1)] \(fmt.string(from: item.createdAt)) (\(String(format: "%.1fs", item.durationSeconds)), \(item.status.rawValue)) \(item.preview)")
        }
    }
}
