# AGENTS.md

Echo 是纯个人自用的极简 macOS 菜单栏语音转文字工具（纯 Swift 单体应用）。

## 1. 产品定位与反膨胀边界

- 定位：个人 macOS 桌面端实时语音输入工具，核心链路为 `Option+E` -> `AVAudioEngine` 16kHz PCM -> 阿里云百炼 `qwen3-asr-flash-realtime`（`server_vad`）-> Ollama Cloud / DeepSeek 非思考模型润色 -> 备份并恢复剪贴板 `Cmd+V` 上屏。
- 明确不做：移动端、商业化账号/计费、复杂 UI 小精灵、情感分析、多模式状态机、`InputMethodKit`、本地重型 ASR/LLM 守护进程，以及结果黑盒缓存（杜绝串话）。
- 不引入第三方 Swift 包依赖，不创建 `.xcodeproj` 工程文件；坚持 Swift Package Manager（`Package.swift`）+ `scripts/build-app.sh` 命令行打包，在仅安装 CommandLineTools 的 Mac Studio 上即可完整编译测试。
- 未来 Wanda Cloud 的服务端语音转写服务属于独立的 Node.js 宿主机内部服务，在 `wanda-cloud` 仓内推进；本仓仅沉淀可复用的词表格式、ASR 参数与润色 Prompt 规范（详见 `docs/design.md`）。

## 2. 目录结构

- `Sources/EchoCore/`：无 UI 核心库（配置、双层词表、16kHz WAV 读写、百炼 Realtime 客户端与重连、流式润色器、防丢稿历史与管线）。
- `Sources/EchoApp/`：极薄 macOS 菜单栏壳（Carbon 全局热键、`AVAudioEngine` 采集、非激活 `NSPanel` 底部波形浮窗、剪贴板安全粘贴）。
- `Sources/EchoCLI/`：`echo-cli` 命令行联调与音频回放工具（`doctor` / `polish` / `replay` / `history`）。
- `Tests/EchoCoreTests/`：零 Xcode 依赖的单元测试可执行体（`swift run echo-tests`）。
- `scripts/`：打包脚本 `build-app.sh`、本地测试编译安装脚本 `install.sh`、单向配置拉取脚本 `sync-config.sh`、样本对比评测脚本 `benchmark-samples.py`。
- `docs/design.md`：架构、协议、长录音容错与演进备忘。

## 3. 安全与配置红线

- 运行时配置、API Key、个人词表、历史记录与临时录音统一位于 `~/.config/echo/`（目录 `0700`，`config.json` 与 `entries.jsonl` 权限 `0600`）。
- 严禁将任何真实 API Key、个人录音 `.wav`/`.ogg`、私人历史记录或主机隐私地址提交至 Git 仓库，也不得在日志或终端输出中打印明文密钥。
- macOS 体验红线：
  - 全局热键必须走 Carbon `RegisterEventHotKey` 干净吞掉 `Option+E` 死键，不请求「输入监控」权限。
  - 底部波形浮窗必须使用 `NSPanel` + `.nonactivatingPanel`，绝不抢走前台应用焦点。
  - 每次录音同步增量写本地 WAV 留底，按结束键先落盘 ASR 原文再调润色，保证十几分钟长口述在任何网络异常下不丢稿。

## 4. 开发与交付验证

每次修改代码后、交付前必须依次通过：

```bash
swift run echo-tests
./scripts/build-app.sh
```

涉及协议、参数、Prompt 或架构调整时，同步更新 `docs/design.md` 与 `README.md`。
