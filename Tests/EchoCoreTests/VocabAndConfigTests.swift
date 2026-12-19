import EchoCore
import Foundation

private func permissions(_ url: URL) throws -> Int? {
    try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
}

private func withConfigDirectory(_ url: URL, _ body: () throws -> Void) throws {
    guard let previous = ProcessInfo.processInfo.environment["ECHO_CONFIG_DIR"] else {
        throw TestFailure(description: "missing test config directory")
    }
    try expect(setenv("ECHO_CONFIG_DIR", url.path, 1) == 0, "cannot override config directory")
    defer { setenv("ECHO_CONFIG_DIR", previous, 1) }
    try expect(EchoPaths.configDirectory.path == url.path, "config override was not applied")
    try body()
}

extension TestRunner {
    func vocabAndConfigTests() async {
        await runTest("vocabParsingAndProjections") {
            let raw = """
            # comment
            // slash comment
            Echo
            Swift CLI
            echo
            Swfit CLI -> Swift CLI
            Type Script => TypeScript
            git hub → GitHub
            """
            let vocab = Vocab.parse(raw)
            try expect(vocab.terms == ["Echo", "Swift CLI", "TypeScript", "GitHub"], "unexpected terms: \(vocab.terms)")
            try expect(vocab.mappings.count == 3, "expected 3 mappings")
            try expect(vocab.mappings[0] == VocabMapping(wrong: "Swfit CLI", right: "Swift CLI"), "mapping mismatch")
            try expect(vocab.asrCorpusText() == "Echo, Swift CLI, TypeScript, GitHub", "corpus mismatch")
            try expect(vocab.asrCorpusText(maxChars: 15) == "Echo, Swift CLI", "corpus maxChars cap failed")
            try expect(vocab.asrCorpusText(maxChars: 14) == "Echo", "truncated a multi-word term")
            try expect(vocab.llmPromptSection().contains("Swfit CLI -> Swift CLI"), "llm prompt missing mapping")
        }

        await runTest("hotkeyPhysicalEqualityAndDisplay") {
            let standard = try NormalizedHotkey(HotkeyConfig())
            try expect(standard.key == .e && standard.modifiers == [.option], "default physical combination changed")
            try expect(standard.displayName == "Option+E", "default display changed")
            let first = try NormalizedHotkey(HotkeyConfig(key: "E", modifiers: ["ALT", "cmd", "Ctrl", "shift", "option"]))
            let second = try NormalizedHotkey(HotkeyConfig(modifiers: ["Shift", "CONTROL", "Command", "Option"]))
            try expect(first == second && first != standard, "expected alias/order insensitive equality")
            try expect(first.displayName == "Control+Option+Shift+Command+E", "non-canonical display")
            let space = try NormalizedHotkey(HotkeyConfig(key: "SPACE"))
            try expect(space.key == .space && space != standard && space.displayName == "Option+Space", "incorrect physical key")
            let other = try NormalizedHotkey(HotkeyConfig(key: "Return", modifiers: ["CMD", "command"]))
            try expect(other.key == .return && other.modifiers == [.command], "alias was not deduplicated")
        }

        await runTest("hotkeyRejectsInvalidCombinations") {
            let cases: [(HotkeyConfig, HotkeyValidationError, String)] = [
                (HotkeyConfig(key: "invalid"), .invalidKey("invalid"), "无效的热键按键：invalid"),
                (HotkeyConfig(modifiers: []), .missingModifiers, "热键至少需要一个修饰键"),
                (HotkeyConfig(modifiers: [""]), .unknownModifier(""), "未知热键修饰键："),
                (HotkeyConfig(modifiers: ["option", "bogus"]), .unknownModifier("bogus"), "未知热键修饰键：bogus")
            ]
            for (config, expected, message) in cases {
                do {
                    _ = try NormalizedHotkey(config)
                    throw TestFailure(description: "accepted invalid shortcut")
                } catch let error as HotkeyValidationError {
                    try expect(error == expected, "wrong validation error")
                    try expect(error.localizedDescription == message, "menu must identify the invalid key or modifier")
                }
            }
        }

        await runTest("pasteRechecksAppAfterSnapshotAndBeforePosting") {
            try await MainActor.run {
                @MainActor func simulate(_ pids: [pid_t?], writeOK: Bool = true, copyOK: Bool = true) -> (PasteOutcome, [String]) {
                    var sequence = pids.makeIterator()
                    var events = ["snapshot"]
                    let result = PasteGuard.commit(
                        expectedPID: 42,
                        frontmostPID: { events.append("pid"); return sequence.next() ?? nil },
                        write: { events.append("write"); return writeOK },
                        post: { events.append("post") },
                        copy: { events.append("copy"); return copyOK }
                    )
                    return (result, events)
                }
                for changed: pid_t? in [nil, 43] {
                    let early = simulate([changed])
                    try expect(early.0 == .copiedDueToAppSwitch && early.1 == ["snapshot", "pid", "copy"],
                               "snapshot-time switch allowed a transient write or paste")
                    let late = simulate([42, changed])
                    try expect(late.0 == .copiedDueToAppSwitch && late.1 == ["snapshot", "pid", "write", "pid", "copy"],
                               "write-time switch posted Cmd+V")
                }
                let failed = simulate([42], writeOK: false)
                try expect(failed.0 == .pasteFailed && !failed.1.contains("post"), "posted Cmd+V despite failed write")
                try expect(simulate([nil], copyOK: false).0 == .pasteFailed, "copy failure reported as success")
                let ok = simulate([42, 42])
                try expect(ok.0 == .pasted && ok.1 == ["snapshot", "pid", "write", "pid", "post"], "wrong paste order")
            }
        }

        await runTest("endpointSummariesStripCredentialsAndQueries") {
            for (url, expected) in [
                ("wss://user:pass@example.invalid:8443/asr?api_key=xxx&token=yyy#frag", "wss://example.invalid:8443/asr"),
                ("https://example.invalid/v1?arbitrary=private#frag", "https://example.invalid/v1"),
                ("https://example.invalid/proxy/sk-secret123456/v1", "https://example.invalid/***"),
                ("https://example.invalid/proxy/Bearer%20private/v1", "https://example.invalid/***"),
                ("https://example.invalid/token/private/v1", "https://example.invalid/***"),
                ("https://example.invalid/key=private/v1", "https://example.invalid/***"),
                ("not a URL?token=private", "无效地址"),
                ("https:///missing-host?key=secret", "无效地址")
            ] {
                try expect(ErrorSanitizer.endpointSummary(url) == expected, "endpoint summary exposed private fields")
                try expect(ASRError.invalidEndpoint(url).localizedDescription == "无效的 ASR WebSocket 地址：" + expected,
                           "ASR endpoint leaked")
                try expect(PolishError.invalidEndpoint(url).localizedDescription == "无效的 LLM 接口地址：" + expected,
                           "LLM endpoint leaked")
            }
        }

        await runTest("menuClockToastPriorityAndMissingLLMKey") {
            let calendar = Calendar.current
            let noon = calendar.date(bySettingHour: 12, minute: 34, second: 0, of: Date())!
            let yesterday = calendar.date(byAdding: .day, value: -1, to: noon)!
            let fmt = HistoryMenuTime()
            try expect(fmt.string(from: noon) == "12:34", "today should show only the time")
            let expected = DateFormatter()
            expected.locale = Locale(identifier: "en_US_POSIX")
            expected.dateFormat = "MM-dd HH:mm"
            try expect(fmt.string(from: yesterday) == expected.string(from: yesterday), "prior day needs a date")
            for mode in [OverlayMode.recording, .polishing] {
                try expect(!mode.allowsToast(from: .menu), "history copy displaced active session")
                try expect(mode.allowsToast(from: .session), "completion toast suppressed")
            }
            for mode in [OverlayMode.hidden, .toast(message: "提示", isError: false)] {
                try expect(mode.allowsToast(from: .menu), "idle menu toast suppressed")
            }
            let llm = LLMConfig(apiKey: "  ", apiKeyEnv: "TEST_KEY")
            let warning = llm.missingKeyWarning(environment: [:])
            try expect(warning?.contains("llm.enabled=false") == true, "no ASR-only guidance")
            try expect(llm.missingKeyWarning(environment: ["TEST_KEY": "fixture"]) == nil, "ignored env key")
            try expect(LLMConfig(apiKey: "fixture").missingKeyWarning(environment: [:]) == nil, "ignored config key")
            try expect(LLMConfig(enabled: false).missingKeyWarning(environment: [:]) == nil, "warned when disabled")
        }

        await runTest("starterVocabIsPrivateAndDoesNotReplaceFiles") {
            let file = root.appendingPathComponent("starter.txt")
            try Vocab.ensureStarterFile(at: file)
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            try expect(mode == 0o600 && Vocab.load(from: file).terms.contains("Echo"), "invalid starter vocabulary")
            try Data("自定义".utf8).write(to: file)
            try Vocab.ensureStarterFile(at: file)
            try expect(Vocab.load(from: file).terms == ["自定义"], "starter overwrote existing vocabulary")
            let link = root.appendingPathComponent("vocab-link.txt")
            let missing = root.appendingPathComponent("absent.txt")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: missing)
            try Vocab.ensureStarterFile(at: link)
            try expect(!FileManager.default.fileExists(atPath: missing.path), "starter followed a dangling symlink")
        }

        await runTest("upstreamErrorURLsRedactedBeforeDisplay") {
            for scheme in ["http", "https", "ws", "wss"] {
                let url = "\(scheme)://user:pass@example.invalid:8443/path?signature=private#fragment"
                let message = PolishError.httpError(statusCode: 403, body: "失败🙂 \(url) retry").localizedDescription
                try expect(message.contains("\(scheme)://example.invalid:8443/path retry"), "lost safe endpoint")
                for secret in ["user", "pass", "private", "signature", "fragment", "?", "#"] {
                    try expect(!message.contains(secret), "embedded endpoint leaked private fields")
                }
            }
            let adjacent = "failed https://a.invalid/v1,ws://user:pass@b.invalid/v2?signature=private"
            let hint = PolishError.httpError(statusCode: 403, body: adjacent).localizedDescription
            try expect(!hint.contains("user:pass") && !hint.contains("private"), "adjacent URL leaked credentials")
            let body = #"{"error":{"message":"🙂 https://a.invalid/x?secret=first and ws://b.invalid/y#second"}}"#
            let multiple = PolishError.httpError(statusCode: 400, body: body).localizedDescription
            try expect(multiple.hasSuffix("🙂 https://a.invalid/x and ws://b.invalid/y"), "bad multiple-URL redaction")
        }

        await runTest("configAPIKeyResolutionPrefersDirectOverEnv") {
            let asrDirect = ASRConfig(apiKey: "direct-key", apiKeyEnv: "TEST_ASR_KEY")
            try expect(asrDirect.resolvedAPIKey(environment: ["TEST_ASR_KEY": "env-key"]) == "direct-key", "direct key should win")

            let asrEnv = ASRConfig(apiKey: "   ", apiKeyEnv: "TEST_ASR_KEY")
            try expect(asrEnv.resolvedAPIKey(environment: ["TEST_ASR_KEY": "env-key"]) == "env-key", "env fallback failed")

            let llmEnv = LLMConfig(apiKey: "", apiKeyEnv: "TEST_LLM_KEY")
            try expect(llmEnv.resolvedAPIKey(environment: ["TEST_LLM_KEY": "llm-secret"]) == "llm-secret", "llm env fallback failed")
        }

        await runTest("partialConfigPreservesDefaultsAndExplicitThinking") {
            let decoder = JSONDecoder()
            let omitted = try decoder.decode(EchoConfig.self, from: Data(#"{"asr":{},"hotkey":{}}"#.utf8))
            try expect(omitted == EchoConfig(), "empty ASR or hotkey lost defaults")
            let fields = #"{"asr":{"apiKey":"fixture","vadThreshold":0.3},"hotkey":{"key":"r"}}"#
            let customFields = try decoder.decode(EchoConfig.self, from: Data(fields.utf8))
            try expect(customFields.asr == ASRConfig(apiKey: "fixture", vadThreshold: 0.3), "partial ASR mismatch")
            try expect(customFields.hotkey == HotkeyConfig(key: "r"), "missing default modifiers")
            let modifiers = try decoder.decode(HotkeyConfig.self, from: Data(#"{"modifiers":["shift"]}"#.utf8))
            try expect(modifiers == HotkeyConfig(modifiers: ["shift"]), "missing default key")
            for invalid in [#"{"asr":{"vadSilenceMs":"bad"}}"#, #"{"hotkey":{"modifiers":"option"}}"#] {
                try expect((try? decoder.decode(EchoConfig.self, from: Data(invalid.utf8))) == nil, "ignored bad type")
            }
            let empty = try decoder.decode(EchoConfig.self, from: Data(#"{"llm":{}}"#.utf8))
            try expect(empty == EchoConfig(), "empty LLM block changed default credentials, model or limits")
            let partial = try decoder.decode(EchoConfig.self, from: Data(#"{"llm":{"disableThinking":false,"chunkTargetChars":600}}"#.utf8))
            try expect(partial.llm == LLMConfig(disableThinking: false, chunkTargetChars: 600),
                       "missing effort should follow disableThinking without resetting chunk overrides")
            try expect(partial.llm.reasoningEffort.isEmpty, "implicitly disabled thinking")
            let custom = try decoder.decode(LLMConfig.self, from: Data(#"{"chunkPolishThresholdChars":1500}"#.utf8))
            try expect(custom.chunkPolishThresholdChars == 1500, "explicit threshold replaced by new default")
        }

        await runTest("legacyConfigDecodingBackwardsCompatibility") {
            let legacyJSON = """
            {
              "asr": {
                "provider": "dashscope-realtime",
                "endpoint": "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime",
                "model": "qwen3-asr-flash-realtime",
                "apiKey": "",
                "apiKeyEnv": "DASHSCOPE_API_KEY",
                "vadThreshold": 0.2,
                "vadSilenceMs": 800
              },
              "llm": {
                "enabled": true,
                "baseUrl": "https://ollama.com/v1",
                "model": "deepseek-v4.1-flash",
                "apiKey": "",
                "apiKeyEnv": "OLLAMA_API_KEY",
                "disableThinking": true,
                "temperature": 0.1,
                "timeoutSeconds": 120,
                "minCharsToPolish": 4
              },
              "hotkey": { "key": "e", "modifiers": ["option"] },
              "vocabPath": "~/.config/echo/vocab.txt",
              "historyLimit": 20,
              "keepAudioRecordings": 5,
              "pasteRestoreDelayMs": 150,
              "fallbackToRawOnPolishError": true
            }
            """
            let decoded = try JSONDecoder().decode(EchoConfig.self, from: Data(legacyJSON.utf8))
            try expect(decoded.interactionSounds == false, "interactionSounds should default to false")
            try expect(decoded.muteBackgroundAudio == true, "muteBackgroundAudio should default to true")
            try expect(decoded.llm.reasoningEffort == "none", "legacy disableThinking=true should default reasoningEffort to none")
            try expect(decoded.llm.chunkPolishThresholdChars == 1800, "chunkPolishThresholdChars default mismatch")
            try expect(decoded.llm.chunkTargetChars == 850, "chunkTargetChars default mismatch")
            try expect(decoded.llm.maxConcurrentChunks == 3, "maxConcurrentChunks default mismatch")
            let freshDefaults = EchoConfig()
            try expect(freshDefaults.historyLimit == 1000, "default historyLimit should be 1000")
            try expect(freshDefaults.keepAudioRecordings == 1000, "default keepAudioRecordings should be 1000")
        }

        await runTest("vocabLoadExistingAndMissing") {
            let url = root.appendingPathComponent("fixture.txt")
            try expect(Vocab.load(from: url).isEmpty, "missing file should yield an empty vocab")
            let raw = "Echo\n艾可 -> Echo\n"
            try Data(raw.utf8).write(to: url)
            try expect(Vocab.load(from: url) == Vocab.parse(raw), "vocab file did not round-trip")
        }

        await runTest("echoPathsOverrideAndPermissions") {
            try withConfigDirectory(root.appendingPathComponent("paths")) {
                let vocab = root.appendingPathComponent("paths/vocab.txt")
                try expect(EchoConfig().vocabPath.isEmpty, "new configurations should follow the default")
                try expect(EchoConfig().resolvedVocabURL == vocab, "empty vocab path escaped override")
                let legacy = EchoConfig(vocabPath: "~/.config/echo/vocab.txt")
                try expect(legacy.resolvedVocabURL == vocab, "legacy default escaped override")
                let custom = root.appendingPathComponent("custom.txt")
                try expect(EchoConfig(vocabPath: custom.path).resolvedVocabURL == custom, "custom path ignored")

                try expect(EchoPaths.historyFile == root.appendingPathComponent("paths/history/entries.jsonl"),
                           "history escaped the isolated config directory")
                let dirs = [EchoPaths.configDirectory, EchoPaths.historyDirectory, EchoPaths.recordingsDirectory]
                try EchoPaths.ensureDirectories()
                for dir in dirs {
                    try expect(try permissions(dir) == 0o700, "new directory must be private")
                    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
                }
                try EchoPaths.ensureDirectories()
                for dir in dirs {
                    try expect(try permissions(dir) == 0o700, "existing directory permissions not repaired")
                }
            }
        }

        await runTest("configReadOnlyDoesNotBootstrapOrRepair") {
            let dir = root.appendingPathComponent("readonly")
            try withConfigDirectory(dir) {
                let fm = FileManager.default
                try expect(try ConfigLoader.readIfPresent() == nil, "missing config should be nil")
                try expect(!fm.fileExists(atPath: dir.path), "read-only check created a directory")
                try fm.createDirectory(at: dir, withIntermediateDirectories: false)
                try fm.setAttributes([.posixPermissions: 0o750], ofItemAtPath: dir.path)
                let file = EchoPaths.configFile
                try Data(#"{"historyLimit": 9}"#.utf8).write(to: file)
                try expect(try ConfigLoader.readIfPresent()?.historyLimit == 9, "ignored existing config")
                try expect(try permissions(dir) == 0o750, "read-only check repaired permissions")
                try expect(try fm.contentsOfDirectory(atPath: dir.path) == ["config.json"], "created runtime dirs")
                try Data("{".utf8).write(to: file)
                do {
                    _ = try ConfigLoader.readIfPresent()
                    throw TestFailure(description: "malformed config treated as absent")
                } catch is DecodingError {}
            }
        }

        await runTest("configFirstLoadAndSave") {
            try withConfigDirectory(root.appendingPathComponent("first-load")) {
                var config = try ConfigLoader.load()
                try expect(config == EchoConfig(), "unexpected initial config")
                try expect(try permissions(EchoPaths.configFile) == 0o600, "initial config must be private")
                try expect(try permissions(EchoPaths.historyDirectory) == 0o700, "missing private history dir")
                try expect(try permissions(EchoPaths.recordingsDirectory) == 0o700, "missing private recordings dir")
                config.historyLimit = 42
                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: EchoPaths.configFile.path)
                try ConfigLoader.save(config)
                try expect(try ConfigLoader.load() == config, "updated config did not round-trip")
                try expect(try permissions(EchoPaths.configFile) == 0o600, "saved config must be private")
            }
        }

        await runTest("customConfigDoesNotCreateGlobalDirectories") {
            let global = root.appendingPathComponent("unused")
            try withConfigDirectory(global) {
                let export = root.appendingPathComponent("export/config.json")
                let settings = EchoConfig(historyLimit: 4)
                try ConfigLoader.save(settings, to: export)
                try expect(try permissions(export.deletingLastPathComponent()) == 0o700, "insecure export directory")
                try expect(try ConfigLoader.readIfPresent(from: export) == settings, "export lost custom settings")
                let file = root.appendingPathComponent("external/nested/custom.json")
                var config = try ConfigLoader.load(from: file)
                try expect(config == EchoConfig(), "first custom load should create defaults")
                try expect(try permissions(file) == 0o600, "private custom config expected")
                let parent = file.deletingLastPathComponent()
                try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: parent.path)
                config.historyLimit = 31
                try ConfigLoader.save(config, to: file)
                try expect(try ConfigLoader.load(from: file) == config, "custom save did not round-trip")
                try expect(try permissions(parent) == 0o750, "changed external parent permissions")
                try expect(!FileManager.default.fileExists(atPath: global.path), "custom path touched global directory")
            }
        }
    }
}
