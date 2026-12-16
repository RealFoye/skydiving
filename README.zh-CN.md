[English](README.md) · **简体中文**　　[Agent 安装说明](docs/AGENT_START.md) · [隐私](docs/PRIVACY.md) · [更新记录](CHANGELOG.md)

![Skydiving 的悬浮窗和降落伞](docs/media/skydiving.png)

# Skydiving — OpenAI Skydive 的开源替代方案

用自然语言指挥你的电脑，让 AI 看懂屏幕、理解意图、执行操作。你可以问“这个按钮在哪儿”，让它在屏幕上指给你看，也可以说“打开计算器”，让它动手。

**macOS 14+ · v0.1.0-alpha · 源码安装 · MIT**

中文优先的 Mac 桌面助手：中文界面、中文语音，能在你的 App 里看屏幕、点按钮、打字，也可以只指给你看；发送、删除、付款这类操作默认先问你；模型可选 DeepSeek、OpenAI、Anthropic、Gemini、ChatGPT 订阅或本机 Ollama。由 **RealFoye** 维护。底座是 [Freefall](https://github.com/walidboulanouar/freefall) v0.2.0（MIT），见[第三方许可声明](THIRD_PARTY_NOTICES.md)。独立开源项目，与 OpenAI 和 Freefall 项目均无隶属关系。

## 交给你的 Agent 安装

把下面这段话贴给 Codex、Claude Code、Antigravity 或你电脑上的其他编程 Agent：

> 在这台 Mac 上安装 Skydiving，仓库地址 https://github.com/RealFoye/skydiving。先问我要克隆到哪个文件夹，克隆后读里面的 AGENTS.md 和 docs/AGENT_START.md，按步骤做。先检查 macOS、Swift、Python 版本，用 ./scripts/install.sh --isolated 构建，再用 ./scripts/check.sh 自检。任何会改我设置的操作，先说明方案，等我同意再做。不要申请系统权限、读取密钥、截屏、录音、操控其他应用或发布任何东西。做完告诉我：自检是否通过、应用在哪、怎么打开、第一件可以试的事。

[Agent 安装说明](docs/AGENT_START.md)里每一步都写了怎么算成功、失败了怎么办。

## 想试试它能做什么？

![演示从悬浮窗说话到核对微信群草稿的步骤](docs/media/walkthrough.gif)

*内置界面演示，使用虚构群名。点悬浮窗左侧才会展开详情。微信草稿要由你在微信里核对并发送。* [查看静态图](docs/media/preview-zh.png)

下面只是几个例子，不是全部：用自己的话说出要做的事，它在大多数 App 里都能试着去做。微信、Word、备忘录另外有专门的草稿核对。

| 你说 | 接下来会发生什么 |
| --- | --- |
| 这个页面的搜索框在哪？ | “指引”模式在屏幕上标出位置，不动你的鼠标。 |
| 打开计算器 | 后台模式会尝试打开计算器，窗口可能保留在当前应用后面。演练只展示计划。 |
| 新建一个 Word 文档，输入明天上午九点开会 | 先核对正文。点击创建后生成新的 DOCX，交给本机的 Microsoft Word 打开。 |
| 微信在周末骑行群里发送一条消息说明天见 | 先看群名和正文。点“查找并填入草稿”后尝试匹配群聊，结果重名或无法核对时停下。 |
| 在备忘录里用画笔画小猪 | 提供一张内置小猪插图，确认后尝试附到新备忘录。仅支持这张 PNG，无法编辑笔画。 |

这些是中文示例。有些应用不向系统提供足够的界面信息，执行可能停在预览或核对环节。结果不明时，先看看目标应用，避免重复执行。

## 自己动手安装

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
2. **选模型。** 需要看懂屏幕时选支持视觉和工具调用的模型。设置里提供 OpenRouter、OpenAI、Anthropic、Gemini、DeepSeek、本机 Ollama 和通过本机 Codex CLI 登录的 ChatGPT 入口。具体能力和费用取决于所选模型与账户。只支持文本的模型不能直接看图。
3. **说话或打字。** 点麦克风开始，再点一次结束。也可以按住说话键，松开发送。键盘图标打开输入框。可在“设置 → 快捷键”修改组合键。空闲时只显示悬浮窗。
4. **选执行方式。** “指引”只标出位置，“后台”尽量不打断当前工作，“接管”会移动鼠标和操作键盘。连续按两次 Esc 可以叫停操作。

## 隐私与限制

- **先关闭敏感窗口。** 连接期间可能持续采集画面和界面文字。停止操作或光标消失后，连接仍可能保留。要结束共享，退出 Skydiving。打开云端实时模式可能持续传输画面和声音并产生费用。
- **建议保留默认确认。** 可选的“免确认执行”会持续生效，错误操作可能直接发送消息、删除文件或付款。首次试用请用无敏感信息的测试内容。
- 本机普通话听写需要 macOS 26+、支持该功能的设备和系统语言资源。也可以使用键盘输入，或按[本机语音说明](docs/AGENT_START.md#local-voice)连接本地 Whisper 服务。本机转写后的文字仍可能发给云模型。
- 这是早期 macOS 版本。Windows 图形界面、经过 Apple 公证的安装包、应用内自动更新尚未提供。完整数据流和文件位置见[隐私说明](docs/PRIVACY.md)。

[开发与验证](docs/AGENT_START.md#development) · [MIT 许可](LICENSE) · [第三方许可声明](THIRD_PARTY_NOTICES.md)
