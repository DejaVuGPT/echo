import Foundation

public struct ASRConfig: Codable, Equatable, Sendable {
    public var provider: String
    public var endpoint: String
    public var model: String
    public var apiKey: String
    public var apiKeyEnv: String
    public var vadThreshold: Double
    public var vadSilenceMs: Int

    public init(
        provider: String = "dashscope-realtime",
        endpoint: String = "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime",
        model: String = "qwen3-asr-flash-realtime",
        apiKey: String = "",
        apiKeyEnv: String = "DASHSCOPE_API_KEY",
        vadThreshold: Double = 0.2,
        vadSilenceMs: Int = 800
    ) {
        self.provider = provider
        self.endpoint = endpoint
        self.model = model
        self.apiKey = apiKey
        self.apiKeyEnv = apiKeyEnv
        self.vadThreshold = vadThreshold
        self.vadSilenceMs = vadSilenceMs
    }

    public func resolvedAPIKey(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return (environment[apiKeyEnv] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct LLMConfig: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var baseUrl: String
    public var model: String
    public var apiKey: String
    public var apiKeyEnv: String
    public var disableThinking: Bool
    public var temperature: Double
    public var timeoutSeconds: Double
    public var minCharsToPolish: Int

    public init(
        enabled: Bool = true,
        baseUrl: String = "https://ollama.com/v1",
        model: String = "deepseek-v4.1-flash",
        apiKey: String = "",
        apiKeyEnv: String = "OLLAMA_API_KEY",
        disableThinking: Bool = true,
        temperature: Double = 0.1,
        timeoutSeconds: Double = 120,
        minCharsToPolish: Int = 4
    ) {
        self.enabled = enabled
        self.baseUrl = baseUrl
        self.model = model
        self.apiKey = apiKey
        self.apiKeyEnv = apiKeyEnv
        self.disableThinking = disableThinking
        self.temperature = temperature
        self.timeoutSeconds = timeoutSeconds
        self.minCharsToPolish = minCharsToPolish
    }

    public func resolvedAPIKey(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return (environment[apiKeyEnv] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public struct HotkeyConfig: Codable, Equatable, Sendable {
    public var key: String
    public var modifiers: [String]

    public init(key: String = "e", modifiers: [String] = ["option"]) {
        self.key = key
        self.modifiers = modifiers
    }
}

public struct EchoConfig: Codable, Equatable, Sendable {
    public var asr: ASRConfig
    public var llm: LLMConfig
    public var hotkey: HotkeyConfig
    public var vocabPath: String
    public var historyLimit: Int
    public var keepAudioRecordings: Int
    public var pasteRestoreDelayMs: Int
    public var fallbackToRawOnPolishError: Bool

    public init(
        asr: ASRConfig = ASRConfig(),
        llm: LLMConfig = LLMConfig(),
        hotkey: HotkeyConfig = HotkeyConfig(),
        vocabPath: String = "~/.config/echo/vocab.txt",
        historyLimit: Int = 20,
        keepAudioRecordings: Int = 5,
        pasteRestoreDelayMs: Int = 150,
        fallbackToRawOnPolishError: Bool = true
    ) {
        self.asr = asr
        self.llm = llm
        self.hotkey = hotkey
        self.vocabPath = vocabPath
        self.historyLimit = historyLimit
        self.keepAudioRecordings = keepAudioRecordings
        self.pasteRestoreDelayMs = pasteRestoreDelayMs
        self.fallbackToRawOnPolishError = fallbackToRawOnPolishError
    }

    public var resolvedVocabURL: URL {
        EchoPaths.expandTilde(vocabPath)
    }
}

public enum EchoPaths {
    public static var configDirectory: URL {
        let override = ProcessInfo.processInfo.environment["ECHO_CONFIG_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let override, !override.isEmpty {
            return expandTilde(override)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("echo", isDirectory: true)
    }

    public static var configFile: URL {
        configDirectory.appendingPathComponent("config.json", isDirectory: false)
    }

    public static var defaultVocabFile: URL {
        configDirectory.appendingPathComponent("vocab.txt", isDirectory: false)
    }

    public static var historyDirectory: URL {
        configDirectory.appendingPathComponent("history", isDirectory: true)
    }

    public static var historyFile: URL {
        historyDirectory.appendingPathComponent("entries.jsonl", isDirectory: false)
    }

    public static var recordingsDirectory: URL {
        configDirectory.appendingPathComponent("recordings", isDirectory: true)
    }

    public static func expandTilde(_ path: String) -> URL {
        let expanded = NSString(string: path).expandingTildeInPath
        return URL(fileURLWithPath: expanded)
    }

    public static func ensureDirectories() throws {
        let fm = FileManager.default
        for dir in [configDirectory, historyDirectory, recordingsDirectory] {
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: configDirectory.path)
    }
}

public enum ConfigLoader {
    public static func load(from url: URL = EchoPaths.configFile) throws -> EchoConfig {
        try EchoPaths.ensureDirectories()
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            let defaults = EchoConfig()
            try save(defaults, to: url)
            return defaults
        }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        return try decoder.decode(EchoConfig.self, from: data)
    }

    public static func save(_ config: EchoConfig, to url: URL = EchoPaths.configFile) throws {
        let fm = FileManager.default
        let parent = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: parent.path) {
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(config)
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
