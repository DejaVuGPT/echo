# Echo

极简 macOS 菜单栏语音转文字工具。

按 `Option+E` 开始录音，再按一次结束。Echo 用 `AVAudioEngine` 采集 16 kHz 单声道 PCM，增量保存 WAV，同时发送给百炼 `qwen3-asr-flash-realtime`。收到 ASR 原文并成功写入历史后，再由 Ollama Cloud / DeepSeek 润色。启动、录音和整理期间均可按 `Esc` 取消。

停录时记下前台应用 PID。输出时只有 PID 可确认且未变、已获辅助功能权限，才尝试自动粘贴；否则只复制并提示。此检查不区分同一应用的不同窗口。粘贴后按 `pasteRestoreDelayMs`（默认 150 ms，最少 80 ms）延迟恢复剪贴板，期间若用户另行复制，则保留新内容。

## 配置文件

示例见 [config.example.json](config.example.json) 和 [vocab.example.txt](vocab.example.txt)。个人运行时默认目录 `~/.config/echo/`：

- `~/.config/echo/config.json`（权限 `0600`）：ASR 与 LLM 端点、API Key、热键及留底策略
- `~/.config/echo/vocab.txt`：个人词表，支持纯词条与 `错词 -> 正确词` 映射，自动双向注入 ASR 与润色 Prompt
- `~/.config/echo/history/entries.jsonl`：最近 20 条转写记录（含 ASR 原文与整理稿）
- `~/.config/echo/recordings/`：默认保留最近 5 条普通录音（WAV，权限 `0600`）。在途录音和历史中待恢复、转写可能不完整的录音不计入这个上限。

修改 `config.json` 的 `hotkey` 后，空闲时打开菜单即可应用。按键支持 A–Z、Space、Return、Tab，至少需要一个修饰键（Option/Alt、Command/Cmd、Control/Ctrl、Shift）。配置无效或组合被占用时，旧热键继续生效，菜单显示实际组合和错误原因。

停录时 Echo 会排空转换器尾音，再完成识别。收尾时按 `Esc`，提示会区分原文是否已保存；「重新润色并复制」仅在空闲时可用。正常退出时，Echo 最多等待 2 秒排空本地分片，再同步回写已写入部分的 WAV 文件头，并尝试恢复本次录音前的静音状态。

麦克风采集中断时，Echo 会提示并保留 WAV，不自动粘贴可能残缺的文字。只有采集正常、服务端确认识别结束、传输正常且没有语音内容时，Echo 才会将录音视为静音并删除。若识别异常且没有转写，打开「最近记录」中的「[识别失败]」条目，在访达中显示录音文件。若历史写入失败，直接从录音目录查找 WAV。

设置 `ECHO_CONFIG_DIR` 可将配置、历史、录音和默认词表移到专用目录。`vocabPath` 留空或沿用旧默认值 `~/.config/echo/vocab.txt` 时跟随该目录，其他路径按配置读取。

实时识别按录音顺序发送，断线后重试未确认的分片。ASR 收尾默认共用 6 秒时限；超时或丢片会保留录音并提示。润色服务的 HTTP 错误只显示脱敏短摘要，不保存整段响应正文。

## 文档与脚本

- [AGENTS.md](./AGENTS.md)：仓库定位、工程边界与交付验证清单
- [docs/design.md](./docs/design.md)：架构、长录音 `server_vad` 容错、双层词表与 Wanda Cloud 复用边界

## 离线开发与交付验证

使用 macOS、SwiftPM 和 CommandLineTools，无需 Xcode 工程。快速回归可运行 `swift run echo-tests`；未指定 `ECHO_CONFIG_DIR` 时，测试执行器自动使用临时目录。不要把它指向个人配置。

交付前在仓库根目录依次执行：

```bash
./scripts/test-coverage.sh
python3 -m unittest Tests/test_benchmark_samples.py
swift build --product echo-cli
./scripts/build-app.sh
```

覆盖率脚本隔离配置和 profile，检查 `Sources/EchoCore/*.swift` 是否全部计入。全局 Lines ≥ 90%、Functions ≥ 88%、Regions ≥ 85%，单文件 Lines ≥ 80%。运行 `./scripts/test-coverage.sh --html` 可生成本地逐行报告 `.build/coverage/html/index.html`。

[GitHub Actions](.github/workflows/ci.yml) 在推送到 `main` 或向 `main` 提交 PR 时，于 `macos-latest` 执行上述四步。CI 不能替代本机纯 CommandLineTools 构建及 [真机验收](TODO.md)。默认生成 `build/Echo.app`（1.0.0，临时签名），不安装、不启动。

## CLI 只读检查（离线）

`doctor` 和 `history` 不联网，缺少配置时不创建目录。下例指向隔离目录，查看的是该目录的配置状态和历史：

```bash
ECHO_CONFIG_DIR="$PWD/.build/cli-sandbox" swift run echo-cli doctor
ECHO_CONFIG_DIR="$PWD/.build/cli-sandbox" swift run echo-cli history
```

## 显式联网联调与样本评测

`polish`、`replay` 和批量评测会向所配置的服务发送文本或音频，请只在明确同意联网且有权使用样本时运行。默认服务通过环境变量 `DASHSCOPE_API_KEY`、`OLLAMA_API_KEY` 获取凭据。以下示例使用独立的临时配置：

```bash
(
  set -e
  export ECHO_CONFIG_DIR
  ECHO_CONFIG_DIR="$(mktemp -d)"
  trap 'rm -rf "$ECHO_CONFIG_DIR"' EXIT

  # 显式联网：润色文本，或回放 16 kHz 单声道 16-bit WAV/PCM
  swift run echo-cli polish "呃那个我今天试一下 Echo 和 Wanda Bot 的联调"
  swift run echo-cli replay --no-history --verbose /path/to/sample.wav
)
```

`--no-history` 只隔离并清理本次回放的历史与录音，仍读取所选配置和词表。去掉该参数时，回放会在所选目录正常留底。

显式联网批量评测：

```bash
./scripts/benchmark-samples.py /path/to/samples
```

默认报告写入 `/tmp/echo-benchmark-report.md`（`0600`）。评测脚本每次增量构建 CLI，逐样本隔离配置、词表、历史和录音。默认使用内置参数和空词表；可显式传入 `--config /path/to/config.json` 继承服务参数与词表，不读取其中的 Key 作为凭据。报告按成功、空转写、ASR 失败、润色失败、回退原文分类。任一非成功样本都会令脚本返回非零状态；可用 `--allow-failures` 覆盖。报告含原文，使用 `--output` 时请指定仓库外路径。

## 固定权限（本地自签名证书）

为避免每次重新打包后 macOS 要求重新勾选「麦克风」与「辅助功能」权限，可在钥匙串访问中创建一张本地自签名代码签名证书（例如命名为 `Echo Dev`），打包时传入环境变量：

```bash
ECHO_SIGN_IDENTITY="Echo Dev" ./scripts/build-app.sh
```

## 同步到 MacBook

覆盖本机 `/Applications/Echo.app`、双机同步或修改远程配置前必须取得明确授权。以下命令会变更目标主机：

```bash
./scripts/deploy-macbook.sh <user@macbook-host>
```
