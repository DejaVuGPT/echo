#!/usr/bin/env python3
"""Replay local audio samples through a freshly built echo-cli, one private store per sample."""

from __future__ import annotations

import argparse
from collections import Counter
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
from urllib.parse import parse_qsl, urlsplit

FFMPEG_BIN = "/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg"
REPO_ROOT = Path(__file__).resolve().parent.parent
ASR_KEY_ENVS = {
    "dashscope.aliyuncs.com": "DASHSCOPE_API_KEY",
    "dashscope-intl.aliyuncs.com": "DASHSCOPE_API_KEY",
}
LLM_KEY_ENVS = {
    "ollama.com": "OLLAMA_API_KEY",
    "api.deepseek.com": "DEEPSEEK_API_KEY",
    "dashscope.aliyuncs.com": "DASHSCOPE_API_KEY",
}
FORMATS = (".ogg", ".wav", ".pcm", ".m4a", ".mp3")
OUTCOMES = ("成功", "空转写", "ASR 失败", "润色失败", "回退原文")


def build_cli() -> Path:
    subprocess.run(["swift", "build", "--product", "echo-cli"], cwd=REPO_ROOT, check=True)
    bin_dir = subprocess.check_output(["swift", "build", "--show-bin-path"], cwd=REPO_ROOT, text=True)
    return Path(bin_dir.strip()) / "echo-cli"


class KeyEnvError(ValueError):
    pass


def snapshot(config_path: Path | None, llm_api_key_env: str | None = None,
             asr_api_key_env: str | None = None) -> tuple[bytes, bytes]:
    """Opt-in parameter snapshot. Never copy apiKey, custom credential sources or absolute vocab paths."""
    for section, name in (("asr", asr_api_key_env), ("llm", llm_api_key_env)):
        if name is not None and not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name):
            raise KeyEnvError(f"--{section}-api-key-env requires an environment variable name")
    if config_path is None:
        return b"{}", b""
    src = json.loads(config_path.read_text(encoding="utf-8"))
    config = {"fallbackToRawOnPolishError": src.get("fallbackToRawOnPolishError", True)}
    for section, fields, url_field, default_url, override, providers in (
        ("asr", ("provider", "endpoint", "model", "vadThreshold", "vadSilenceMs"),
         "endpoint", "wss://dashscope.aliyuncs.com", asr_api_key_env, ASR_KEY_ENVS),
        ("llm", ("enabled", "baseUrl", "model", "disableThinking", "reasoningEffort", "temperature",
                 "timeoutSeconds", "minCharsToPolish", "chunkPolishThresholdChars", "chunkTargetChars",
                 "maxConcurrentChunks"), "baseUrl", "https://ollama.com/v1", llm_api_key_env, LLM_KEY_ENVS),
    ):
        if section not in src:
            continue
        params = {k: src[section][k] for k in fields if k in src[section]}
        # Only missing/null URLs use Swift's default; an explicit empty URL is not a default.
        endpoint = params.get(url_field)
        url = urlsplit(default_url if endpoint is None else endpoint)
        if url.username is not None or url.fragment or any(k != "model" for k, _ in parse_qsl(url.query, keep_blank_values=True)):
            raise ValueError(f"{section}: use a credential-free endpoint (only the model query is supported)")
        scheme = "wss" if section == "asr" else "https"
        host = url.netloc.lower().removesuffix(":443") if url.scheme == scheme else ""
        env_name = override or providers.get(host)
        if not env_name:
            raise KeyEnvError(f"Custom {section}.{url_field} requires --{section}-api-key-env ENV_NAME")
        config[section] = dict(params, apiKey="", apiKeyEnv=env_name)
    vocab_path = src.get("vocabPath")
    if not vocab_path or vocab_path == "~/.config/echo/vocab.txt":
        vocab = config_path.parent / "vocab.txt"
    else:
        vocab = config_path.parent / Path(vocab_path).expanduser()
    return json.dumps(config).encode(), vocab.read_bytes() if vocab.is_file() else b""


def classify(code: int, entry: dict, stdout: str) -> str:
    # A fallback is persisted as polish_failed even though replay exits successfully.
    status = entry.get("status")
    if not entry and code == 0 and stdout.rstrip().endswith("未识别出有效语音内容。"):
        return "空转写"
    if not entry.get("rawText", "").strip() or entry.get("asrWarning"):
        return "ASR 失败"
    if status == "polish_failed":
        return "回退原文" if code == 0 else "润色失败"
    if status == "raw_saved":
        return "润色失败"
    if code != 0 or status != "completed":
        return "ASR 失败"
    return "成功"


def replay(cli: Path, src: Path, fast: bool, config: bytes, vocab: bytes) -> tuple[str, dict]:
    with tempfile.TemporaryDirectory(prefix="echo-bench-") as tmp:
        root = Path(tmp)
        for name, data in (("config.json", config), ("vocab.txt", vocab)):
            path = root / name
            path.touch(mode=0o600)
            path.write_bytes(data)
        audio = src
        if not src.is_file():
            return "ASR 失败", {}
        if src.suffix.lower() not in {".wav", ".pcm"}:
            audio = root / "sample.wav"
            ffmpeg = FFMPEG_BIN if os.path.exists(FFMPEG_BIN) else "ffmpeg"
            subprocess.run([ffmpeg, "-nostdin", "-y", "-v", "error", "-i", str(src), "-ar", "16000",
                            "-ac", "1", "-c:a", "pcm_s16le", str(audio)], check=True, capture_output=True)
        # Save structured results only inside this sample's private ECHO_CONFIG_DIR.
        cmd = [str(cli), "replay", "--save-history"]
        if fast:
            cmd.append("--fast")
        cmd.append(str(audio))
        proc = subprocess.run(cmd, capture_output=True, text=True, env=dict(os.environ, ECHO_CONFIG_DIR=tmp))
        # Read structured results instead of parsing transcript contents or reporting raw service errors.
        history = root / "history" / "entries.jsonl"
        entry = json.loads(history.read_text(encoding="utf-8")) if history.is_file() else {}
        return classify(proc.returncode, entry, proc.stdout), entry


def load_samples(samples_dir: Path, manifest: Path | None) -> list[dict]:
    if manifest is None:
        return [{"index": i, "name": p.name} for i, p in enumerate(sorted(
            p for p in samples_dir.iterdir() if p.suffix.lower() in FORMATS
        ), 1)]
    data = json.loads(manifest.read_text(encoding="utf-8"))
    rows = data if isinstance(data, list) else data["samples"]
    return [
        {"index": i, "name": row.get("audio_filename") or row.get("filename") or "",
         "id": row.get("id"), "duration": row.get("duration"),
         "reference_text": (row.get("reference_text") or row.get("refined_text") or "").strip()}
        for i, row in enumerate(rows, 1)
    ]


class RejectedSample(ValueError):
    pass


def resolve_sample(samples_root: Path, item: dict) -> Path:
    # Check each candidate before testing existence. A rejected name must never fall
    # through to a different file via the manifest ID.
    names = [item["name"]] if item["name"] else []
    if item.get("id"):
        names.extend(f"{item['id']}{ext}" for ext in FORMATS)
    for name in names:
        try:
            audio = samples_root / name
            resolved = audio.resolve()
        except (OSError, ValueError, RuntimeError) as exc:
            raise RejectedSample from exc
        if Path(name).is_absolute() or not resolved.is_relative_to(samples_root):
            raise RejectedSample
        if resolved.is_file():
            return resolved
    raise FileNotFoundError


def write_report(path: Path, lines: list[str]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    # The default destination is shared /tmp. Publish a private file without following a stale symlink.
    with tempfile.TemporaryDirectory(dir=path.parent) as tmp:
        report = Path(tmp) / "report.md"
        report.touch(mode=0o600)
        report.write_text("\n".join(lines), encoding="utf-8")
        report.replace(path)


def main() -> int:
    parser = argparse.ArgumentParser(description="Benchmark Echo against local audio samples using environment credentials")
    parser.add_argument("samples_dir", help="Directory containing audio samples (and optional samples.json)")
    parser.add_argument("--manifest", help="Optional samples.json path")
    parser.add_argument("--config", help="Opt in to model/endpoint settings and vocab snapshot from config.json; keys come from environment only")
    parser.add_argument("--asr-api-key-env", metavar="ENV_NAME",
                        help="ASR key environment variable for --config (required for custom endpoints)")
    parser.add_argument("--llm-api-key-env", metavar="ENV_NAME",
                        help="LLM key environment variable for --config (required for custom endpoints)")
    parser.add_argument("--output", default="/tmp/echo-benchmark-report.md", help="Private Markdown report (default: %(default)s)")
    parser.add_argument("--realtime", action="store_true", help="Stream at 1x realtime instead of 4x --fast")
    parser.add_argument("--only", help="Comma-separated 1-based sample indices, e.g. 7,8,13")
    parser.add_argument("--limit", type=int, default=0, help="Optional max number of samples")
    parser.add_argument("--allow-failures", action="store_true", help="Exit successfully despite failed, empty or fallback samples")
    args = parser.parse_args()

    samples_dir = Path(args.samples_dir).expanduser()
    if not samples_dir.is_dir():
        parser.error("Samples directory not found")
    manifest = Path(args.manifest).expanduser() if args.manifest else next(
        (p for p in (samples_dir.parent / "samples.json", samples_dir / "samples.json") if p.is_file()), None
    )
    samples_root = samples_dir.resolve()
    items = load_samples(samples_root, manifest)
    if args.only:
        wanted = {int(x) for x in args.only.split(",")}
        items = [it for it in items if it["index"] in wanted]
    if args.limit > 0:
        items = items[:args.limit]
    if not items:
        parser.error("No audio samples found")

    try:
        config, vocab = snapshot(Path(args.config).expanduser() if args.config else None,
                                 llm_api_key_env=args.llm_api_key_env, asr_api_key_env=args.asr_api_key_env)
    except KeyEnvError as exc:
        parser.error(str(exc))
    cli = build_cli()
    counts = Counter()
    details = []
    latencies = {"asrLatencyMs": [], "polishLatencyMs": []}
    for item in items:
        start = time.monotonic()
        name = "样本文件"
        reason = ""
        try:
            src = resolve_sample(samples_root, item)
            name = src.name
            outcome, entry = replay(cli, src, not args.realtime, config, vocab)
        except RejectedSample:
            outcome, entry = "ASR 失败", {}
            reason = "（路径越界拒绝：样本必须位于指定目录内）"
        except (OSError, subprocess.CalledProcessError, ValueError):
            outcome, entry = "ASR 失败", {}
        wall_ms = int((time.monotonic() - start) * 1000)
        counts[outcome] += 1
        print(f"[{item['index']}] {name}: {outcome}{reason}", flush=True)
        for field, values in latencies.items():
            if isinstance(entry.get(field), int):
                values.append(entry[field])
        duration = item.get("duration")
        dur_str = f"{duration:.1f}s" if isinstance(duration, (int, float)) else "-"
        details.extend([f"## 样本 {item['index']}：{name}（时长 {dur_str}）", "", f"- 状态：{outcome}{reason}",
                        f"- 耗时：ASR 收尾 {entry.get('asrLatencyMs', '-')} ms / 润色 {entry.get('polishLatencyMs', '-')} ms / 总计 {wall_ms} ms"])
        if item.get("reference_text"):
            details.append(f"- 参考结果：{item['reference_text']}")
        details.extend([f"- Echo ASR 原文：{entry.get('rawText') or '(空)'}",
                        f"- Echo 润色稿：{entry.get('polishedText') or '(空)'}", ""])

    summary = " / ".join(f"{name} {counts[name]}" for name in OUTCOMES)
    averages = [sum(times) // len(times) if times else "-" for times in latencies.values()]
    output = Path(args.output).expanduser()
    write_report(output, ["# Echo 样本录音评测报告", "", f"样本目录：`{samples_dir}`，共 {len(items)} 条。",
                          "", summary, "", f"平均延迟：ASR 收尾 {averages[0]} ms，润色 {averages[1]} ms。", "", *details])
    print(f"{summary}\nReport written to: {output}")
    return 0 if args.allow_failures or counts["成功"] == len(items) else 1


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as exc:
        print(f"Benchmark setup or report failed: {type(exc).__name__}", file=sys.stderr)
        raise SystemExit(1)
