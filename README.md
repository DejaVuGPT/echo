# Echo

极简 macOS 菜单栏语音转文字工具：

`Option+E` 即刻开麦并弹出中心对称实时声波浮窗 -> `AVAudioEngine` 采集 16kHz PCM -> 并行建连阿里云百炼 `qwen3-asr-flash-realtime`（`server_vad` 实时流式，支持连续十几分钟口述与断线重连） -> `Option+E` 结束并立即落盘 ASR 原文 -> Ollama Cloud / DeepSeek 非思考模型流式润色（长稿自动分段并发，胶囊实时透出阶段与字数进度；启动、录音及整理期均支持 `Esc` 取消） -> 校验焦点未切换后备份并恢复剪贴板完成 `Cmd+V` 上屏。

## 配置文件

默认目录 `~/.config/echo/`：

- `~/.config/echo/config.json`（权限 `0600`）：ASR 与 LLM 端点、API Key、热键及留底策略
- `~/.config/echo/vocab.txt`：个人词表，支持纯词条与 `错词 -> 正确词` 映射，自动双向注入 ASR 与润色 Prompt
- `~/.config/echo/history/entries.jsonl`：最近 20 条转写记录（含 ASR 原文与整理稿）
- `~/.config/echo/recordings/`：默认保留最近 5 条普通录音（WAV，权限 `0600`）。在途录音和历史中待恢复、转写可能不完整的录音不计入这个上限。

停录时 Echo 会排空转换器尾音，再完成识别。收尾时按 `Esc`，提示会区分原文是否已保存；「重新润色并复制」仅在空闲时可用。正常退出时，Echo 会同步写完在录 WAV 的文件头，并尝试恢复本次录音前的静音状态。

麦克风采集中断时，Echo 会提示并保留 WAV，不自动粘贴可能残缺的文字。只有采集正常、服务端确认识别结束、传输正常且没有语音内容时，Echo 才会将录音视为静音并删除。若识别异常且没有转写，打开「最近记录」中的「[识别失败]」条目，在访达中显示录音文件。若历史写入失败，直接从录音目录查找 WAV。

设置 `ECHO_CONFIG_DIR` 可将配置、历史、录音和默认词表移到专用目录。`vocabPath` 留空或沿用旧默认值 `~/.config/echo/vocab.txt` 时跟随该目录，其他路径按配置读取。

实时识别按录音顺序发送，断线后重试未确认的分片。停录收尾默认最多等待 6 秒；超时或丢片会保留录音并提示。润色服务的 HTTP 错误只显示脱敏短摘要，不保存整段响应正文。

## 文档与脚本

- [AGENTS.md](./AGENTS.md)：仓库定位、工程边界与交付验证清单
- [docs/design.md](./docs/design.md)：架构、长录音 `server_vad` 容错、双层词表与 Wanda Cloud 复用边界

## 开发、测试与打包（无需 Xcode 工程）

```bash
# 离线单元测试（未指定 ECHO_CONFIG_DIR 时自动使用临时目录，结束后清理）
swift run echo-tests

# 检查本地配置
swift run echo-cli doctor

# 单测润色效果与延迟
swift run echo-cli polish "呃那个我今天试一下 Echo 和 WandaBot 的联调"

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

## 同步到 MacBook

```bash
./scripts/deploy-macbook.sh <user@macbook-host>
```
