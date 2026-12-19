"""Offline integration checks for the locally built echo-cli. Run swift build --product echo-cli first."""

import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class CLITests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = subprocess.check_output(["swift", "build", "--show-bin-path"], text=True, cwd=ROOT)
        cls.cli = Path(directory.strip()) / "echo-cli"

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="echo-cli-tests-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.config_dir = self.root / "config"
        self.config_dir.mkdir()
        self.env = dict(os.environ, ECHO_CONFIG_DIR=str(self.config_dir), TMPDIR=temp.name,
                        DASHSCOPE_API_KEY="offline-fixture", OLLAMA_API_KEY="")
        self.config = json.loads((ROOT / "config.example.json").read_text())
        # Reject before creating a socket, even if the parent environment has real credentials.
        self.config["asr"]["endpoint"] = "invalid-scheme:offline"

    def invoke(self, *args):
        (self.config_dir / "config.json").write_text(json.dumps(self.config))
        return subprocess.run([self.cli, *args], env=self.env, text=True, capture_output=True, timeout=10)

    def test_replay_requires_explicit_save(self):
        sample = self.root / "sample.pcm"
        sample.write_bytes(bytes(3200))
        for flags, expected in [((), 1), (("--no-history",), 1), (("--no-history", "--save-history"), 2)]:
            result = self.invoke("replay", *flags, sample)
            self.assertEqual(result.returncode, expected)
            self.assertEqual([p.name for p in self.config_dir.iterdir()], ["config.json"])
            self.assertFalse(list(self.root.glob("echo-replay-*")))
        result = self.invoke("replay", "--save-history", sample)
        self.assertEqual(result.returncode, 1)
        self.assertIn("无效的 ASR", result.stderr)
        self.assertTrue((self.config_dir / "history").is_dir())
        self.assertTrue((self.config_dir / "recordings/pending").is_dir())
        self.assertFalse(list(self.config_dir.rglob("*.wav")))

    def test_doctor_redacts_path_credentials(self):
        self.config["llm"]["apiKey"] = "llm-offline-value"
        for path in ("sk-secret123456", "llm-offline-value"):
            with self.subTest(path=path):
                self.config["asr"]["endpoint"] = "wss://asr.invalid/proxy/offline-fixture/v1"
                self.config["llm"]["baseUrl"] = f"https://llm.invalid/proxy/{path}/v1"
                result = self.invoke("doctor")
                self.assertEqual(result.returncode, 0)
                self.assertIn("wss://asr.invalid", result.stdout)
                self.assertIn("https://llm.invalid", result.stdout)
                for secret in ("offline-fixture", path):
                    self.assertNotIn(secret, result.stdout + result.stderr)

    def test_doctor_never_prints_url_credentials(self):
        self.config["asr"]["endpoint"] = "wss://user:pass@asr.invalid:444/path?api_key=xxx&token=yyy#frag"
        self.config["llm"]["baseUrl"] = "https://llm.invalid/v1?private=xyz#frag"
        result = self.invoke("doctor")
        self.assertEqual(result.returncode, 0)
        self.assertIn("wss://asr.invalid:444/path", result.stdout)
        self.assertIn("https://llm.invalid/v1", result.stdout)
        for secret in ("user:pass", "xxx", "yyy", "xyz", "#frag", "offline-fixture"):
            self.assertNotIn(secret, result.stdout + result.stderr)

    def test_history_truncates_by_default_and_supports_all(self):
        history_dir = self.config_dir / "history"
        history_dir.mkdir()
        entries = [
            json.dumps({
                "id": f"e-{i}",
                "createdAt": f"2026-12-19T12:{i:02d}:00Z",
                "durationSeconds": 1.5,
                "rawText": f"原文 {i}",
                "polishedText": f"整理 {i}",
                "status": "completed",
            }, ensure_ascii=False)
            for i in range(25)
        ]
        (history_dir / "entries.jsonl").write_text("\n".join(entries) + "\n")

        default_out = self.invoke("history")
        self.assertEqual(default_out.returncode, 0)
        self.assertIn("仅展示最近 20 条（共 25 条）", default_out.stdout)
        self.assertIn("[20] ", default_out.stdout)
        self.assertNotIn("[21] ", default_out.stdout)

        all_out = self.invoke("history", "--all")
        self.assertEqual(all_out.returncode, 0)
        self.assertIn("[25] ", all_out.stdout)
        self.assertNotIn("仅展示最近 20 条", all_out.stdout)

        bad_arg = self.invoke("history", "--unknown")
        self.assertEqual(bad_arg.returncode, 2)


if __name__ == "__main__":
    unittest.main()
