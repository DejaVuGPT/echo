"""Offline benchmark checks. No Swift build, service, real samples or user config required."""

from contextlib import redirect_stdout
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
