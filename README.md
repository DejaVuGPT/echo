# Echo

极简 macOS 菜单栏语音转文字工具：

`Option+E` 即刻开麦并弹出中心对称实时声波浮窗 -> `AVAudioEngine` 采集 16kHz PCM -> 并行建连阿里云百炼 `qwen3-asr-flash-realtime`（`server_vad` 实时流式，支持连续十几分钟口述与断线重连） -> `Option+E` 结束并立即落盘 ASR 原文 -> Ollama Cloud / DeepSeek 非思考模型流式润色（长稿自动分段并发，胶囊实时透出阶段与字数进度；录音及整理期均支持 `Esc` 取消） -> 校验焦点未切换后备份并恢复剪贴板完成 `Cmd+V` 上屏。

## 配置文件

默认目录 `~/.config/echo/`：

- `~/.config/echo/config.json`（权限 `0600`）：ASR 与 LLM 端点、API Key、热键及留底策略
- `~/.config/echo/vocab.txt`：个人词表，支持纯词条与 `错词 -> 正确词` 映射，自动双向注入 ASR 与润色 Prompt
- `~/.config/echo/history/entries.jsonl`：最近 20 条转写记录（含 ASR 原文与整理稿）
- `~/.config/echo/recordings/`：最近 5 条临时录音 WAV 留底，防止网络异常丢稿

## 文档与脚本

- [AGENTS.md](./AGENTS.md)：仓库定位、工程边界与交付验证清单
- [docs/design.md](./docs/design.md)：架构、长录音 `server_vad` 容错、双层词表与 Wanda Cloud 复用边界

## 开发、测试与打包（无需 Xcode 工程）

```bash
# 单元测试（无需 Xcode）
swift run echo-tests

# 检查本地配置
swift run echo-cli doctor

# 单测润色效果与延迟
swift run echo-cli polish "呃那个我今天试一下 Echo 和 Wanda Bot 的联调"

# 回放 16kHz 单声道 WAV/PCM 音频全链路实测
swift run echo-cli replay --verbose /path/to/sample.wav

# 批量回放样本录音对比 Typeless 输出（生成 build/benchmark-report.md）
./scripts/benchmark-samples.py ~/Sync/Typeless/samples

# 编译打包 build/Echo.app
./scripts/build-app.sh
```

## 固定权限（本地自签名证书）

为避免每次重新打包后 macOS 要求重新勾选「麦克风」与「辅助功能」权限，可在钥匙串访问中创建一张本地自签名代码签名证书（例如命名为 `Echo Dev`），打包时传入环境变量：

```bash
ECHO_SIGN_IDENTITY="Echo Dev" ./scripts/build-app.sh
```

## 本地安装与跨机同步

本机单测、编译打包、停旧进程并安装到 `/Applications/Echo.app`（支持 `--skip-tests`、`--no-launch`）：

```bash
./scripts/install.sh
```

MacBook 拉取最新代码并本地编译安装：

```bash
git pull && ./scripts/install.sh
```

从 Mac Studio 单向同步配置与词表（仅拉取 `~/.config/echo/config.json` 与 `vocab.txt` 并校正 `0700`/`0600` 权限，不覆盖本机 `history/` 与 `recordings/`；支持 `--vocab-only`、`--dry-run` 及 `ECHO_SYNC_HOST` 环境变量）：

```bash
./scripts/sync-config.sh mac-studio
```
