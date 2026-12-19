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
            let options = Array(args.dropFirst())
            switch command {
            case "doctor":
                guard options.isEmpty else { usageError("doctor 不接受参数：\(options[0])") }
                try runDoctor()
            case "polish":
                try await runPolish(args: options)
            case "replay":
                try await runReplay(args: options)
            case "history":
                try runHistory(args: options)
            case "-h", "--help", "help":
                printUsage()
            default:
                usageError("未知命令：\(command)")
            }
        } catch {
            fputs("错误：\(error.localizedDescription)\n", stderr)
            if command == "replay", args.contains("--save-history"), case PipelineFailure.asrFailed = error {
                fputs("录音已保留在 recordings/pending/。\n", stderr)
            }
            exit(1)
        }
    }

    static func usageError(_ message: String) -> Never {
        fputs("参数错误：\(message)\n", stderr)
        printUsage()
        exit(2)
    }

    static func printUsage() {
        print("""
        echo-cli — Echo 语音转文字命令行调试与回放工具

        用法：
          echo-cli doctor                                 只读检查配置、词表与 API Key 就绪状态
          echo-cli polish [--app <名称>] <待润色文本>      单测 DeepSeek / Ollama Cloud 润色效果与延迟
          echo-cli replay [--fast] [--no-polish] [--verbose] [--save-history | --no-history] <audio.wav|pcm>
                                                          回放 16kHz 单声道音频，默认隔离历史与录音（同 --no-history）
                                                          --save-history 才写入所选配置目录
          echo-cli history [--all]                        查看最近转写历史记录（默认前 20 条）
        """)
    }

    static func runDoctor() throws {
        let saved = try ConfigLoader.readIfPresent()
        let config = saved ?? EchoConfig()
        let vocab = Vocab.load(from: config.resolvedVocabURL)
        let asrKey = config.asr.resolvedAPIKey()
        let llmKey = config.llm.resolvedAPIKey()

        print("配置文件：\(EchoPaths.configFile.path)")
        if saved == nil { print("尚未创建，将使用默认配置") }
        print("词表文件：\(config.resolvedVocabURL.path)（词条 \(vocab.terms.count) 个，纠错映射 \(vocab.mappings.count) 条）")
        print("ASR 节点：\(ErrorSanitizer.endpointSummary(config.asr.endpoint, apiKey: asrKey))")
        print("ASR Key：\(asrKey.isEmpty ? "未配置（请填 config.json asr.apiKey 或环境变量 \(config.asr.apiKeyEnv)）" : "已配置（长度 \(asrKey.count)）")")
        let effortDisplay = config.llm.reasoningEffort.isEmpty ? "default" : config.llm.reasoningEffort
        print("LLM 节点：\(ErrorSanitizer.endpointSummary(config.llm.baseUrl, apiKey: llmKey)) · 模型 \(config.llm.model) · 推理档位=\(effortDisplay)")
        print("LLM Key：\(llmKey.isEmpty ? "未配置（请填 config.json llm.apiKey 或环境变量 \(config.llm.apiKeyEnv)）" : "已配置（长度 \(llmKey.count)）")")
        print("全局热键：\(try NormalizedHotkey(config.hotkey).displayName)")
    }

    static func runPolish(args: [String]) async throws {
        var activeApp: String?
        var textParts: [String] = []
        var arguments = args.makeIterator()
        while let arg = arguments.next() {
            switch arg {
            case "--app":
                guard let name = arguments.next(), !name.hasPrefix("--"), !name.isEmpty else {
                    usageError("--app 需要应用名称")
                }
                activeApp = name
            default:
                guard !arg.hasPrefix("--") else { usageError("未知选项：\(arg)") }
                textParts.append(arg)
            }
        }
        let raw = textParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { usageError("请提供待润色文本") }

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
        var saveHistory = false
        var audioPath: String?

        for arg in args {
            switch arg {
            case "--fast": fast = true
            case "--no-polish": noPolish = true
            case "--verbose": verbose = true
            case "--save-history": saveHistory = true
            case "--no-history": break // Explicit alias for the isolated default.
            default:
                guard !arg.hasPrefix("--") else { usageError("未知选项：\(arg)") }
                guard audioPath == nil else { usageError("只能指定一个音频文件") }
                audioPath = arg
            }
        }

        guard let audioPath, !audioPath.isEmpty else { usageError("请指定 16kHz 单声道 16-bit WAV 或 PCM 文件路径") }

        if saveHistory && args.contains("--no-history") {
            usageError("--save-history 与 --no-history 不能同时指定")
        }
        let config = try saveHistory ? ConfigLoader.load() : (ConfigLoader.readIfPresent() ?? EchoConfig())
        guard !config.asr.resolvedAPIKey().isEmpty else {
            throw ASRError.missingAPIKey(config.asr.apiKeyEnv)
        }
        let url = EchoPaths.expandTilde(audioPath)
        let pcm = try AudioFormat.readPCM16(from: url)
        let durationSec = Double(pcm.count) / Double(AudioFormat.bytesPerSecond)
        print(String(format: "音频：%@（%.2f 秒，%d 字节）", url.lastPathComponent, durationSec, pcm.count))

        let fm = FileManager.default
        let temp = saveHistory ? nil : fm.temporaryDirectory.appendingPathComponent("echo-replay-\(UUID().uuidString)")
        if let temp {
            try fm.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        defer {
            if let temp {
                do { try fm.removeItem(at: temp) }
                catch { fputs("无法清理临时回放目录：\(temp.path)\n", stderr) }
            }
        }
        let historyStore = HistoryStore(
            fileURL: temp?.appendingPathComponent("history/entries.jsonl") ?? EchoPaths.historyFile,
            recordingsDir: temp?.appendingPathComponent("recordings") ?? EchoPaths.recordingsDirectory,
            limit: config.historyLimit, keepRecordings: config.keepAudioRecordings
        )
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
        do {
            for offset in stride(from: 0, to: pcm.count, by: chunkSize) {
                try Task.checkCancellation()
                let end = min(pcm.count, offset + chunkSize)
                await pipeline.appendAudio(pcm.subdata(in: offset..<end))
                try await Task.sleep(nanoseconds: sleepNs)
            }
        } catch {
            await pipeline.cancel()
            throw error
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

    static func runHistory(args: [String]) throws {
        var showAll = false
        for arg in args {
            switch arg {
            case "--all": showAll = true
            default: usageError("history 不接受参数：\(arg)")
            }
        }
        let config = try ConfigLoader.readIfPresent() ?? EchoConfig()
        let store = HistoryStore(limit: config.historyLimit, keepRecordings: config.keepAudioRecordings)
        let defaultLimit = 20
        let (items, totalCount) = store.recentPage(limit: showAll ? .max : defaultLimit)
        if items.isEmpty {
            print("暂无历史记录。")
            return
        }
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm:ss"
        for (idx, item) in items.enumerated() {
            print("[\(idx + 1)] \(fmt.string(from: item.createdAt)) (\(String(format: "%.1fs", item.durationSeconds)), \(item.status.rawValue)) \(item.preview)")
        }
        if !showAll && totalCount > defaultLimit {
            print("仅展示最近 \(defaultLimit) 条（共 \(totalCount) 条），加 --all 查看全部。")
        }
    }
}
