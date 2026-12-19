[English](README.md) · **简体中文**　　[Mac 安装](docs/AGENT_START.md) · [Windows 安装](docs/AGENT_START_WINDOWS.md) · [隐私](docs/PRIVACY.md) · [更新记录](CHANGELOG.md)　　[![macOS 和 Windows 源码检查](https://github.com/RealFoye/skydiving/actions/workflows/check.yml/badge.svg?branch=main)](https://github.com/RealFoye/skydiving/actions/workflows/check.yml)

# Skydiving · 类似 OpenAI Skydive 的开源桌面助手

**用中文说出你想做的事，或在悬浮窗里打字。** [安装 Mac 版](docs/AGENT_START.md) 或 [Windows 11 x64 预览版](docs/AGENT_START_WINDOWS.md)。在 Mac 上可以选择下列方式。

| 替你做 | 带你做 | 先演练 |
| --- | --- | --- |
| 选「后台」让它尽量不打断你。允许「接管」后，它可以用你的鼠标和键盘。 | 选「指引」，它在屏幕上圈出目标、画箭头，由你点击。 | 选「演练」，先看它打算点哪里、输入什么，不改动目标应用。 |

**macOS 14+ · v0.1.0-alpha · 源码安装 · MIT** · 中英文界面，支持云端模型或本机 Ollama。

**Windows 预览版** · 可以在练习窗口里连做三步，也可以起草文字、新建 Word 文档。是否附上选定窗口的画面由你决定。可以直接下载 GitHub 自动构建好的程序，也可以从源码构建。[安装与自检](docs/AGENT_START_WINDOWS.md) · [功能说明](clients/windows/README.md)

由 **RealFoye** 维护，基于 [Freefall](https://github.com/walidboulanouar/freefall) v0.2.0（MIT）。本项目独立开发，与 OpenAI 及 Freefall 团队无隶属关系。[第三方许可声明](THIRD_PARTY_NOTICES.md)

![Skydiving 的桌面悬浮窗，带有键盘、设置和麦克风入口](docs/media/skydiving.png)

## 交给你的 Agent 安装

<details>
<summary><b>Mac</b>：展开安装提示词，复制给 Mac 上的 Codex、Claude Code 或其他编程助手</summary>

> 在这台 Mac 上安装 Skydiving，仓库地址 https://github.com/RealFoye/skydiving。先问我要克隆到哪个文件夹，克隆后读里面的 AGENTS.md 和 docs/AGENT_START.md，按步骤做。先检查 macOS、Swift、Python 版本，用 ./scripts/install.sh --isolated 构建，再用 ./scripts/check.sh 自检。任何会改我设置的操作，先说明方案，等我同意再做。不要申请系统权限、读取密钥、截屏、录音、操控其他应用或发布任何东西。请告诉我自检结果、应用位置、打开方式和第一件可以试的事。

</details>

<details>
<summary><b>Windows</b>：展开安装提示词，复制给 Windows 上的 Codex、Claude Code 或其他编程助手</summary>

> 在这台 Windows 电脑上安装 Skydiving，仓库地址 https://github.com/RealFoye/skydiving。先读 https://github.com/RealFoye/skydiving/blob/main/docs/AGENT_START_WINDOWS.md 和仓库根目录的 AGENTS.md，按步骤做。先问我想直接下载自动构建好的程序，还是从源码构建；需要安装 Rust 或 Visual Studio 生成工具时，先说明要装什么、大概多大，等我同意。从源码构建的，用 clients\windows\scripts\verify_setup.ps1 构建并自检。不要关闭杀毒软件或 SmartScreen，不要读取密钥、截屏、录音、操控其他应用或发布任何东西。最后告诉我自检结果、程序位置、打开方式和第一件可以试的事。

</details>

也可以按 [Mac 安装指南](docs/AGENT_START.md) 或 [Windows 安装指南](docs/AGENT_START_WINDOWS.md) 逐步操作。下方有手动安装命令。

## 它怎么知道下一步做什么？

处理需要看屏幕的任务时，Skydiving 会把当前画面和应用提供的控件信息交给你选的模型。模型规划操作，Mac 客户端按顺序执行并回报结果。下一轮规划会参考更新后的画面。应用能提供哪些控件、模型能否看图，都会影响效果。

**想先试试指引？** 选「指引」，问“这个页面的搜索框在哪？” 它会尝试标出位置，鼠标仍由你控制。只想熟悉界面，可以先用无需密钥的 Demo。

## 多个窗口一起做事

Mac 的后台模式和 Windows 的[并行窗口](clients/windows/README.md)都支持两到三个窗口并行工作。Mac 从悬浮窗选「并行任务」，或输入「一边在备忘录查找春游，一边在日历查看下周安排」。在分配页为每项任务选择不同应用的一个窗口，检查将分享的内容并确认。标有编号的彩色光标只作提示。按下按钮或填写空白字段都要逐项核对。可以单独暂停或停止，连按两次 Esc 停止整组。

Mac 每个应用只能有一个符合条件的标准窗口。Windows 允许同一进程的不同窗口，运行时需保持 Skydiving 在前台。并行时只使用目标窗口的具名控件，不发屏幕图像，不动实体键鼠。跨窗口传值和前后依赖的步骤请作为同一项顺序任务处理。参阅[隐私与操作边界](docs/PRIVACY.md)和[分窗协议](protocol/parallel-windows.md)。

## 从一句话到一份草稿

![悬浮窗显示微信草稿，点开后可以核对群名与正文](docs/media/walkthrough.gif)

*这段界面演示使用虚构数据。点悬浮窗左侧展开详情。发送前仍须单独核对对象和正文。* [查看静态图](docs/media/preview-zh.png)

下面是几个中文示例。微信、QQ、Word 和备忘录有专门的本地预览，表里列的是你可以先核对的内容。

| 你说 | 悬浮窗里能看到什么 |
| --- | --- |
| 微信在周末骑行群里发送一条消息说明天见 | 类型为群聊，群名为“周末骑行群”，正文为“明天见”。尝试填入草稿时只匹配该分类下的唯一全名，重名或无法核对时停下。 |
| 新建一个 Word 文档，输入明天上午九点开会 | 新文档的正文是“明天上午九点开会”。可以改好文字再点“创建并打开 Word 文档”。 |
| 在备忘录里用画笔画小猪 | 预览一张可插入新备忘录的固定 PNG 插图。切到接管模式后，支持看图的模型会先选好画笔，几轮内画完整幅画，每一笔都是一次真实的按下、拖动、松开（Mac 上的备忘录、无边记；每幅画只确认一次，全权模式下不确认）。 |

多步骤请求可用前一步的结果。独立的文字处理和画面分析可以并行，使用键鼠的步骤依次执行。并行会增加模型调用次数。其他应用走通用桌面操作流程。

这些预览有离线测试。微信和 QQ 实发、备忘录逐笔绘制仍需实机验证。实际写入取决于应用版本、权限和执行模式。结果不明时请先检查目标应用，避免重复操作。

## 自己动手安装 Mac 版

准备 macOS 14 以上系统、带 Swift 6 的 Xcode 或命令行工具，以及 Python 3.11+ 或 uv。推荐 Python 3.12。初次安装需要联网下载依赖。

```sh
git clone https://github.com/RealFoye/skydiving.git
cd skydiving
./scripts/install.sh
./scripts/check.sh
open app/build/Skydiving.app
```

安装脚本会在当前目录创建 `.venv`，并更新本机的 `~/Library/Application Support/Skydiving/brain.json`。请保留源码目录。已有可用版本、只想试编译，或需要排错时，请看[隔离安装与自检](docs/AGENT_START.md)。

![中文首次设置界面](docs/media/guide-zh.png)

1. **先试演练。** 选 Demo，无需密钥。它按固定脚本预览，不会真的打开应用。真实使用前，先阅读共享说明，按需给 Skydiving 授予屏幕录制、辅助功能和麦克风权限。
2. **选模型。** 需要看懂屏幕时选支持视觉和工具调用的模型。设置里提供 OpenRouter、OpenAI、Anthropic、Gemini、DeepSeek、本机 Ollama 和 ChatGPT 订阅。选择「登录 ChatGPT」，在官方网页完成授权后可使用 Codex 额度。首次可能需要下载并校验官方组件。Windows 需带有内置服务的版本。具体能力和费用取决于所选模型与账户。只支持文本的模型不能直接看图。
3. **说话或打字。** 点麦克风开始，再点一次结束。也可以按住说话键。本机普通话支持实时字幕。松开后终稿显示约 1.25 秒就直接发出，期间可点“编辑”或按 Esc 取消。想每次先确认，可在设置里打开“发送前核对语音”。键盘图标打开输入框。可在“设置 → 快捷键”修改组合键。空闲时只显示悬浮窗。
4. **选执行方式。** “指引”只标出位置，“后台”尽量不打断当前工作，“接管”会移动鼠标和操作键盘。连续按两次 Esc 可以叫停操作。

## 自己动手安装 Windows 版

**不装开发工具：** 登录 GitHub 后打开[自动构建页](https://github.com/RealFoye/skydiving/actions/workflows/check.yml)，点最新一次 `main` 分支上通过的运行，在页面底部下载 `skydiving-windows-x64`，解压后双击 `skydiving.exe`。程序没有发行签名，出现“Windows 已保护你的电脑”时，由你决定是否“仍要运行”。每次构建保留 30 天。

**从源码构建：** 准备 Windows 11 x64、Rust（MSVC 工具链）和带“使用 C++ 的桌面开发”的 Visual Studio 2022 生成工具，然后在 PowerShell 里运行：

```powershell
git clone https://github.com/RealFoye/skydiving.git
cd skydiving
powershell -NoProfile -ExecutionPolicy Bypass -File clients\windows\scripts\verify_setup.ps1
```

最后一行是 `Windows build verified.` 就成功了，程序在 `clients\target\release\skydiving.exe`。第一次先试[练习窗口](docs/AGENT_START_WINDOWS.md#step-7)，不需要模型和密钥。

## 隐私与限制

- **先关闭敏感窗口。** 连接期间可能持续采集画面和界面文字。停止操作或光标消失后，连接仍可能保留。要结束共享，退出 Skydiving。打开云端实时模式可能持续传输画面和声音并产生费用。
- **发送、删除、付款和按坐标操作等需要明确确认。** “减少低风险询问”只适用于普通输入框。想完全不被询问，可在设置里打开“全权模式”（默认关闭）：开启后发送、删除、付款和按坐标操作都会直接执行，只有密码框和危险的系统命令仍然不碰。首次试用请用无敏感信息的测试内容。
- 本机普通话听写需要 macOS 26+、支持该功能的设备和系统语言资源。也可以使用键盘输入，或按[本机语音说明](docs/AGENT_START.md#local-voice)连接本地 Whisper 服务。本机转写后的文字仍可能发给云模型。
- Mac 版暂未提供 Apple 公证安装包和应用内自动更新。[Windows 预览版](clients/windows/README.md)按选定窗口操作，可另配本机中文听写。数据流和文件位置见[隐私说明](docs/PRIVACY.md)。

[开发与验证](docs/AGENT_START.md#development) · [MIT 许可](LICENSE) · [第三方许可声明](THIRD_PARTY_NOTICES.md)
