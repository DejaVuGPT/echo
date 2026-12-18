#!/usr/bin/env python3
"""Batch A/B benchmark: replay Typeless .ogg/.wav samples through echo-cli and generate Markdown report."""

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

FFMPEG_BIN = "/opt/homebrew/opt/ffmpeg-full/bin/ffmpeg"
REPO_ROOT = Path(__file__).resolve().parent.parent


def convert_to_16k_wav(src: Path, dst: Path) -> None:
    ffmpeg = FFMPEG_BIN if os.path.exists(FFMPEG_BIN) else "ffmpeg"
    cmd = [
        ffmpeg, "-nostdin", "-y", "-v", "error",
        "-i", str(src),
        "-ar", "16000", "-ac", "1", "-c:a", "pcm_s16le",
        str(dst),
    ]
    subprocess.run(cmd, check=True)


def run_echo_replay(cli_bin: Path, wav_path: Path, fast: bool) -> dict:
    cmd = [str(cli_bin), "replay"]
    if fast:
        cmd.append("--fast")
    cmd.append(str(wav_path))

    t0 = time.time()
    proc = subprocess.run(cmd, capture_output=True, text=True)
    wall_ms = int((time.time() - t0) * 1000)

    out = proc.stdout
    asr_ms = None
    polish_ms = None
    raw_text = ""
    polished_text = ""

    m_asr = re.search(r"=== ASR 原文（收尾等待 (\d+) ms） ===\n([\s\S]*?)(?=\n=== 润色结果|\Z)", out)
    if m_asr:
        asr_ms = int(m_asr.group(1))
        raw_text = m_asr.group(2).strip()

    m_pol = re.search(r"=== 润色结果（耗时 (\d+) ms[^）]*） ===\n([\s\S]*?)(?=\n润色告警：|\Z)", out)
    if m_pol:
        polish_ms = int(m_pol.group(1))
        polished_text = m_pol.group(2).strip()

    return {
        "returncode": proc.returncode,
        "wall_ms": wall_ms,
        "asr_ms": asr_ms,
        "polish_ms": polish_ms,
        "raw_text": raw_text,
        "polished_text": polished_text,
        "stderr": proc.stderr.strip(),
    }


def load_samples(samples_dir: Path, manifest_path: Path | None) -> list[dict]:
    if manifest_path and manifest_path.exists():
        data = json.loads(manifest_path.read_text(encoding="utf-8"))
        rows = data if isinstance(data, list) else data.get("samples", [])
        items = []
        for idx, row in enumerate(rows, 1):
            fname = row.get("audio_filename") or row.get("filename") or ""
            audio = samples_dir / fname if fname else None
            if not audio or not audio.exists():
                audio_id = row.get("id") or ""
                for ext in (".ogg", ".wav", ".pcm", ".m4a", ".mp3"):
                    cand = samples_dir / f"{audio_id}{ext}"
                    if cand.exists():
                        audio = cand
                        break
            if audio and audio.exists():
                items.append({
                    "index": idx,
                    "id": row.get("id") or audio.stem,
                    "duration": row.get("duration"),
                    "typeless_text": (row.get("refined_text") or "").strip(),
                    "audio_path": audio,
                })
        return items

    audio_files = sorted(
        p for p in samples_dir.iterdir()
        if p.is_file() and p.suffix.lower() in {".ogg", ".wav", ".pcm", ".m4a", ".mp3"}
    )
    return [
        {
            "index": idx,
            "id": p.stem,
            "duration": None,
            "typeless_text": "",
            "audio_path": p,
        }
        for idx, p in enumerate(audio_files, 1)
    ]


def main() -> int:
    parser = argparse.ArgumentParser(description="Benchmark Echo against Typeless audio samples")
    parser.add_argument("samples_dir", nargs="?", default=os.path.expanduser("~/Sync/Typeless/samples"))
    parser.add_argument("--manifest", default=None, help="Optional samples.json path")
    parser.add_argument("--output", default=str(REPO_ROOT / "build" / "benchmark-report.md"))
    parser.add_argument("--realtime", action="store_true", help="Stream at 1x realtime instead of 4x --fast")
    parser.add_argument("--only", default="", help="Comma-separated 1-based sample indices, e.g. 7,8,13,16,17,19,20")
    parser.add_argument("--limit", type=int, default=0, help="Optional max number of samples")
    args = parser.parse_args()

    samples_dir = Path(os.path.expanduser(args.samples_dir))
    if not samples_dir.exists():
        print(f"Samples directory not found: {samples_dir}", file=sys.stderr)
        return 1

    manifest = Path(os.path.expanduser(args.manifest)) if args.manifest else (samples_dir.parent / "samples.json")
    if not manifest.exists():
        manifest = samples_dir / "samples.json"

    cli_bin = REPO_ROOT / ".build" / "debug" / "echo-cli"
    if not cli_bin.exists():
        subprocess.run(["swift", "build", "--product", "echo-cli"], cwd=REPO_ROOT, check=True)

    items = load_samples(samples_dir, manifest if manifest.exists() else None)
    if args.only.strip():
        wanted = {int(x.strip()) for x in args.only.split(",") if x.strip().isdigit()}
        items = [it for it in items if it["index"] in wanted]
    if args.limit > 0:
        items = items[: args.limit]
    if not items:
        print("No audio samples found.", file=sys.stderr)
        return 1

    report_lines = [
        "# Echo vs Typeless 样本录音评测报告",
        "",
        f"样本目录：`{samples_dir}`，共 {len(items)} 条。",
        "",
    ]

    asr_latencies = []
    polish_latencies = []

    with tempfile.TemporaryDirectory(prefix="echo-bench-") as tmp:
        tmp_dir = Path(tmp)
        for item in items:
            src = item["audio_path"]
            print(f"[{item['index']}/{len(items)}] {src.name} ...", flush=True)
            wav_path = tmp_dir / f"{item['index']:03d}.wav"
            if src.suffix.lower() in {".wav", ".pcm"}:
                wav_path = src
            else:
                convert_to_16k_wav(src, wav_path)

            res = run_echo_replay(cli_bin, wav_path, fast=not args.realtime)
            if res["asr_ms"] is not None:
                asr_latencies.append(res["asr_ms"])
            if res["polish_ms"] is not None:
                polish_latencies.append(res["polish_ms"])

            dur_str = f"{item['duration']:.1f}s" if isinstance(item["duration"], (int, float)) else "-"
            report_lines.append(f"## 样本 {item['index']}：{src.name}（时长 {dur_str}）")
            report_lines.append("")
            report_lines.append(
                f"- 耗时：ASR 收尾 {res['asr_ms']} ms / 润色 {res['polish_ms']} ms / 总计 {res['wall_ms']} ms"
            )
            if item["typeless_text"]:
                report_lines.append(f"- Typeless 原结果：{item['typeless_text']}")
            report_lines.append(f"- Echo ASR 原文：{res['raw_text'] or '(空)'}")
            report_lines.append(f"- Echo 润色稿：{res['polished_text'] or '(空)'}")
            if res["stderr"]:
                report_lines.append(f"- 警告：`{res['stderr']}`")
            report_lines.append("")

    if asr_latencies or polish_latencies:
        avg_asr = sum(asr_latencies) // max(1, len(asr_latencies))
        avg_pol = sum(polish_latencies) // max(1, len(polish_latencies))
        report_lines.insert(3, f"平均延迟：ASR 收尾 {avg_asr} ms，DeepSeek 润色 {avg_pol} ms。")
        report_lines.insert(4, "")

    out_path = Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text("\n".join(report_lines), encoding="utf-8")
    print(f"\nReport written to: {out_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
