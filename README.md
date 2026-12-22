# Rill Recorder

Rill Recorder 是一个实验性的 macOS 本机录屏与录音项目，本仓库对应 `v0.14.0` 源码快照。项目尚未完整收尾，已停止主动开发，不承诺持续维护、后续系统兼容或处理 Issue 和 Pull Request。

## 独立性说明

- 本项目是独立实现，与任何商业录屏产品、公司或其作者均无关联，也未获得任何第三方背书。
- 仓库只包含本项目自行编写的 Swift 源码与文档。仓库不包含第三方模型、模型权重、命令行程序、安装包、应用图标、测试媒体或商业产品资源。
- 公开仓库前未进行商标或法律检索。计划再次发行或商用前，请自行核对名称、商标和所在地区的法律要求。

## 当前能力

- 主显示器、单个窗口、自定义区域画面录制，以及仅音频录制。
- H.264 或 HEVC 视频，MOV 或 MP4 容器，以及 M4A 音频输出。
- 系统声音与麦克风双路采集。两路独立显示约 20 Hz 峰值、dBFS、削波、接近削波和连续 5 秒无信号状态。
- 暂停时冻结电平快照，继续时保留当前读数并排除暂停时长，停止时归零。
- 录制中对开始时已启用的系统声音或麦克风音轨静音和解除静音。静音期间写入同格式、同时间戳的全零 PCM，保留原音轨和时间线。
- 全局快捷键、录制书签、屏幕标注、摄像头画中画、作品库和重命名。
- 可选的本机语音识别与纪要整理流程，依赖用户自行提供的兼容工具和模型，详见下文。

## 已知限制

- 当前版本只支持静音录制开始时已经启用的音轨，不支持在录制中途创建或新增音轨。开始录制后，采集源和写入器音轨结构保持固定。
- 多显示器同时标注需要在真实多显示器环境继续复核。
- 游戏环形闪回、在线同步、按键回显和 AI 音色转换尚未实现。
- 语音识别、会议纪要和大模型整理功能未随仓库分发所需二进制或模型。缺少这些文件时，相关功能不可用。
- 打包脚本使用本机 ad-hoc 签名，未进行 Apple Developer ID 签名或公证。首次打开可能被 Gatekeeper 拦截。
- 项目没有 CI、版本发布承诺或完整的自动测试矩阵。

## 环境要求

- macOS 13 或更高版本
- Xcode 或 Apple Command Line Tools，支持 Swift 5.9
- `arm64` 或 `x86_64` Mac

## 构建与打包

直接编译命令行产物：

```bash
swift build -c release --product RillRecorder
```

生成带权限说明和 ad-hoc 签名的应用包：

```bash
bash Scripts/package-app.sh native
```

也可以指定架构：

```bash
bash Scripts/package-app.sh arm64
bash Scripts/package-app.sh x86_64
bash Scripts/package-app.sh universal
```

产物位于 `dist/Rill Recorder.app`。直接运行未打包的命令行可执行文件时，系统无法读取 `Info.plist` 中的权限用途说明，实际测试请使用应用包。

首次使用需要在“系统设置 → 隐私与安全性”中授予屏幕与系统音频录制、麦克风和摄像头权限。修改权限后，按系统提示重新打开应用。

## 基础自测

```bash
BIN_DIR="$(swift build -c release --show-bin-path)"
"$BIN_DIR/RillRecorder" --self-test ./selftest-output
"$BIN_DIR/RillRecorder" --audio-level-selftest ./selftest-output/audio-level
```

`--audio-level-selftest` 读取并写回合成 PCM 数据，不依赖实际麦克风。实际屏幕采集和系统声音测试仍需要授予系统权限并使用真实设备。

## 可选的本地 AI 组件

本仓库不包含 `whisper-cli`、`llama-completion` 或任何模型文件。需要语音识别和本地纪要整理时，请从相应上游项目自行构建或获取兼容文件并遵守其许可。

将文件放入打包后的应用：

```text
Rill Recorder.app/Contents/MacOS/whisper-cli
Rill Recorder.app/Contents/MacOS/llama-completion
Rill Recorder.app/Contents/Resources/Models/ggml-small-q5_1.bin
Rill Recorder.app/Contents/Resources/Models/ggml-silero-v6.2.0.bin
Rill Recorder.app/Contents/Resources/Models/Qwen2.5-1.5B-Instruct-Q4_K_M.gguf
```

相关组件缺失时，录制、电平检测和静音功能不受影响。不要从未知来源获取可执行文件或模型。

## 隐私

源码未包含网络上传、账户系统或遥测代码。录屏、系统声音、麦克风和摄像头数据由本机处理并写入本机文件。是否联网取决于你自行加入的外部工具和模型。

录制可能包含个人信息和敏感内容。请自行确认录制行为已获得必要授权，并妥善保管输出文件。

## 许可证

本项目使用 [MIT License](LICENSE)。软件按“现状”提供，不附带任何明示或默示担保。

## English

Rill Recorder is an experimental, unmaintained macOS screen and audio recording source snapshot. It is an independent implementation and is not affiliated with or endorsed by any commercial recording product or company. The repository contains original Swift source and documentation only. No third-party binaries, model weights, media, or commercial assets are bundled. See the Chinese sections above for build steps, known limitations, optional local AI dependencies, and privacy notes. Licensed under the MIT License.
