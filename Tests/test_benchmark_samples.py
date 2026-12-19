"""Offline benchmark checks. No Swift build, service, real samples or user config required."""

from contextlib import redirect_stderr, redirect_stdout
import importlib.util
import io
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "benchmark-samples.py"
spec = importlib.util.spec_from_file_location("benchmark", SCRIPT)
bench = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bench)


class BenchmarkTests(unittest.TestCase):
    def test_classification(self):
        completed = {"status": "completed", "rawText": "原文", "polishedText": "整理稿"}
        failed = {"status": "polish_failed", "rawText": "原文"}
        for code, entry, output, expected in [
            (0, completed, "", "成功"),
            (0, {}, "未识别出有效语音内容。\n", "空转写"),
            (1, {}, "", "ASR 失败"),
            (0, dict(completed, asrWarning="丢片"), "", "ASR 失败"),
            (1, failed, "", "润色失败"),
            (0, failed, "", "回退原文"),
        ]:
            with self.subTest(outcome=expected):
                self.assertEqual(bench.classify(code, entry, output), expected)

    def test_rejects_escaping_paths_before_conversion_or_replay(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            samples = base / "samples"
            samples.mkdir()
            outside = base / "outside.ogg"
            outside.write_bytes(b"not audio")
            (samples / "link.ogg").symlink_to(outside)
            (samples / "fallback.pcm").write_bytes(bytes(16))
            manifest = samples / "samples.json"
            manifest.write_text(json.dumps([
                {"filename": str(outside)},
                {"audio_filename": "../outside.ogg", "id": "fallback"},
                {"filename": "link.ogg"},
                {"id": "../outside"},
            ]))
            output = base / "report.md"
            argv = [str(SCRIPT), str(samples), "--manifest", str(manifest), "--output", str(output)]
            with patch.object(sys, "argv", argv), patch.object(bench, "build_cli", return_value=Path("unused")), \
                 patch.object(subprocess, "run") as run, redirect_stdout(io.StringIO()):
                self.assertEqual(bench.main(), 1)
                run.assert_not_called()
            text = output.read_text()
            self.assertIn("ASR 失败 4", text)
            self.assertEqual(text.count("路径越界拒绝"), 4)
            self.assertNotIn(str(outside), text)
            with self.assertRaises(bench.RejectedSample):
                bench.resolve_sample(samples.resolve(), {"name": "link.ogg"})
            self.assertEqual(bench.resolve_sample(samples.resolve(), {"name": "", "id": "fallback"}),
                             (samples / "fallback.pcm").resolve())

    def test_snapshot_matches_exact_llm_provider_without_copying_credentials(self):
        with tempfile.TemporaryDirectory() as temp:
            config = Path(temp) / "config.json"
            for url, expected in [
                ("https://ollama.com/v1", "OLLAMA_API_KEY"),
                ("https://API.DeepSeek.com:443/v1", "DEEPSEEK_API_KEY"),
                ("https://dashscope.aliyuncs.com/compatible-mode/v1", "DASHSCOPE_API_KEY"),
            ]:
                with self.subTest(expected=expected):
                    config.write_text(json.dumps({
                        "asr": {"apiKey": "unused", "apiKeyEnv": "OTHER"},
                        "llm": {"baseUrl": url, "apiKey": "unused", "apiKeyEnv": "OTHER"},
                    }))
                    params = json.loads(bench.snapshot(config)[0])
                    self.assertEqual(params["asr"], {"apiKey": "", "apiKeyEnv": "DASHSCOPE_API_KEY"})
                    self.assertEqual(params["llm"], {"baseUrl": url, "apiKey": "", "apiKeyEnv": expected})

    def test_asr_snapshot_only_trusts_standard_wss_endpoints(self):
        with tempfile.TemporaryDirectory() as temp:
            config = Path(temp) / "config.json"
            for endpoint in [{}, {"endpoint": None},
                             {"endpoint": "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=test"},
                             {"endpoint": "WSS://DashScope-Intl.AliyunCS.com:443/realtime"}]:
                with self.subTest(endpoint=endpoint):
                    config.write_text(json.dumps({"asr": dict(endpoint, apiKey="unused", apiKeyEnv="OTHER")}))
                    self.assertEqual(json.loads(bench.snapshot(config)[0])["asr"],
                                     dict(endpoint, apiKey="", apiKeyEnv="DASHSCOPE_API_KEY"))
            for url in ["", "ws://dashscope.aliyuncs.com", "https://dashscope-intl.aliyuncs.com",
                        "wss://dashscope.aliyuncs.com:8443/v1", "wss://dashscope.aliyuncs.com.invalid/v1",
                        "wss://other.invalid/dashscope-intl.aliyuncs.com"]:
                with self.subTest(url=url):
                    config.write_text(json.dumps({"asr": {"endpoint": url, "apiKeyEnv": "OTHER"}}))
                    with self.assertRaisesRegex(ValueError, "--asr-api-key-env"):
                        bench.snapshot(config, llm_api_key_env="CUSTOM_LLM")
            for invalid in ["", "1BAD", "not-a-name", "BAD=VALUE"]:
                with self.assertRaisesRegex(ValueError, "--asr-api-key-env"):
                    bench.snapshot(config, asr_api_key_env=invalid)

    def test_custom_asr_cli_requires_own_environment_before_build(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            (base / "a.pcm").write_bytes(bytes(16))
            config = base / "config.json"
            url = "wss://custom.invalid/realtime"
            config.write_text(json.dumps({"asr": {"endpoint": url, "apiKey": "unused", "apiKeyEnv": "OTHER"},
                                          "llm": {"baseUrl": "https://custom.invalid/v1"}}))
            argv = [str(SCRIPT), str(base), "--config", str(config), "--output", str(base / "report.md"),
                    "--llm-api-key-env", "CUSTOM_LLM"]
            errors = io.StringIO()
            with patch.object(sys, "argv", argv), patch.object(bench, "build_cli") as build, \
                 patch.object(bench, "replay", return_value=("成功", {})) as replay, \
                 redirect_stderr(errors), redirect_stdout(io.StringIO()):
                with self.assertRaises(SystemExit) as failure:
                    bench.main()
                self.assertEqual(failure.exception.code, 2)
                self.assertIn("--asr-api-key-env", errors.getvalue())
                self.assertNotIn("custom.invalid", errors.getvalue())
                build.assert_not_called()
                replay.assert_not_called()
                argv.extend(["--asr-api-key-env", "CUSTOM_ASR"])
                self.assertEqual(bench.main(), 0)
                params = json.loads(replay.call_args.args[3])
                self.assertEqual(params["asr"], {"endpoint": url, "apiKey": "", "apiKeyEnv": "CUSTOM_ASR"})
                self.assertEqual(params["llm"]["apiKeyEnv"], "CUSTOM_LLM")

    def test_custom_endpoints_require_explicit_environment_name(self):
        with tempfile.TemporaryDirectory() as temp:
            config = Path(temp) / "config.json"
            for url in ["https://ollama.com.example.org/v1", "https://other.invalid/api.deepseek.com",
                        "http://ollama.com/v1", "https://dashscope.aliyuncs.com:8443/v1", "http://localhost:11434/v1"]:
                config.write_text(json.dumps({"llm": {"baseUrl": url, "apiKeyEnv": "OTHER", "apiKey": "unused"}}))
                with self.subTest(url=url):
                    with self.assertRaisesRegex(ValueError, "--llm-api-key-env"):
                        bench.snapshot(config)
                    params = json.loads(bench.snapshot(config, "CUSTOM_KEY")[0])
                    self.assertEqual(params["llm"], {"baseUrl": url, "apiKey": "", "apiKeyEnv": "CUSTOM_KEY"})
            for invalid in ["", "1BAD", "not-a-name", "BAD=VALUE"]:
                with self.assertRaisesRegex(ValueError, "--llm-api-key-env"):
                    bench.snapshot(config, invalid)
            for url in ["https://user:pass@ollama.com/v1", "https://other.invalid/v1?token=private"]:
                config.write_text(json.dumps({"llm": {"baseUrl": url}}))
                with self.assertRaisesRegex(ValueError, "credential-free"):
                    bench.snapshot(config, "CUSTOM_KEY")

    def test_custom_endpoint_cli_rejects_before_build_and_passes_override(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            (base / "a.pcm").write_bytes(bytes(16))
            config = base / "config.json"
            config.write_text(json.dumps({"llm": {"baseUrl": "https://custom.invalid/v1", "apiKey": "unused"}}))
            argv = [str(SCRIPT), str(base), "--config", str(config), "--output", str(base / "report.md")]
            errors = io.StringIO()
            with patch.object(sys, "argv", argv), patch.object(bench, "build_cli") as build, \
                 patch.object(bench, "replay", return_value=("成功", {})) as replay, \
                 redirect_stderr(errors), redirect_stdout(io.StringIO()):
                with self.assertRaises(SystemExit) as failure:
                    bench.main()
                self.assertEqual(failure.exception.code, 2)
                self.assertIn("--llm-api-key-env", errors.getvalue())
                self.assertNotIn("custom.invalid", errors.getvalue())
                build.assert_not_called()
                replay.assert_not_called()
                argv.extend(["--llm-api-key-env", "CUSTOM_KEY"])
                self.assertEqual(bench.main(), 0)
                self.assertEqual(json.loads(replay.call_args.args[3])["llm"]["apiKeyEnv"], "CUSTOM_KEY")

    def test_snapshot_and_isolated_replays(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            samples = base / "samples"
            samples.mkdir()
            for name in ("a.pcm", "b.pcm"):
                (samples / name).write_bytes(bytes(16))
            config = base / "config.json"
            config.write_text(json.dumps({
                "llm": {"apiKey": "not-a-real-key", "apiKeyEnv": "OTHER", "model": "test-model"},
                "vocabPath": "custom.txt",
            }))
            (base / "custom.txt").write_bytes(b"test vocab")
            report = base / "output.md"
            roots = []
            builds = []

            def fake_run(cmd, **kwargs):
                if cmd[0] == "swift":
                    builds.append(cmd)
                    return subprocess.CompletedProcess(cmd, 0)
                self.assertEqual(cmd[:4], ["/test-bin/echo-cli", "replay", "--save-history", "--fast"])
                root = Path(kwargs["env"]["ECHO_CONFIG_DIR"])
                self.assertNotIn(root, roots)
                roots.append(root)
                self.assertEqual({p.name for p in root.iterdir()}, {"config.json", "vocab.txt"})
                self.assertEqual((root / "vocab.txt").read_bytes(), b"test vocab")
                llm = json.loads((root / "config.json").read_text())["llm"]
                self.assertEqual(llm, {"model": "test-model", "apiKey": "", "apiKeyEnv": "OLLAMA_API_KEY"})
                (root / "history").mkdir()
                status = "completed" if cmd[-1].endswith("a.pcm") else "polish_failed"
                (root / "history/entries.jsonl").write_text(json.dumps({"status": status, "rawText": "测试"}))
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="private failure details")

            for extra, code in [([], 1), (["--allow-failures"], 0)]:
                argv = [str(SCRIPT), str(samples), "--config", str(config), "--output", str(report), *extra]
                with patch.object(sys, "argv", argv), patch.object(subprocess, "run", fake_run), \
                     patch.object(subprocess, "check_output", return_value="/test-bin\n"), redirect_stdout(io.StringIO()):
                    self.assertEqual(bench.main(), code)
                self.assertFalse(any(root.exists() for root in roots))
                text = report.read_text()
                self.assertIn("成功 1 / 空转写 0 / ASR 失败 0 / 润色失败 0 / 回退原文 1", text)
                self.assertNotIn("private failure details", text)
                self.assertEqual(report.stat().st_mode & 0o777, 0o600)
            self.assertEqual(builds, [["swift", "build", "--product", "echo-cli"]] * 2)
            self.assertEqual(len(roots), 4)


if __name__ == "__main__":
    unittest.main()
