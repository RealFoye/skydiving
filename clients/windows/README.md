# Skydiving for Windows · Windows 11 x64 预览版

**安装 · Install**：按 [Windows 安装与自检](../../docs/AGENT_START_WINDOWS.md) 做，可以直接下载 GitHub 自动构建好的 `skydiving.exe`，也可以从源码构建：在仓库根目录运行 `powershell -NoProfile -ExecutionPolicy Bypass -File clients\windows\scripts\verify_setup.ps1`，最后一行是 `Windows build verified.` 即成功。下面是各项功能的说明。

Follow the [Windows setup guide](../../docs/AGENT_START_WINDOWS.md): download the prebuilt `skydiving.exe` from GitHub's automatic build, or build from source with `clients\windows\scripts\verify_setup.ps1` (success ends with `Windows build verified.`). The sections below describe each feature.

## 内置大脑与单窗口会话 · Private window sessions

安装 `brain/` 后，普通 AI 核对、只指引、自动填空和内置大脑选项默认走同一 `/v1/session`。它在本机通过继承管道连接独立的 Python 进程，不需要监听端口。用户选择 8765 服务，或缺少便携环境时的直连模型，保留原来的兼容通道。任务开始后不会在连接中断时自动切换服务或重复操作。只指引不会提交输入。

With the bundled runtime, all AI window modes use the shared `/v1/session` router over private pipes. The explicit port 8765 provider and direct connections without a bundle retain compatibility mode. An interrupted task never changes providers or replays an action. Guide mode posts no input.

单窗口任务中，键入或说出「教我怎么保存」或「画一棵树，不要操作」，AI 本次只提供指引。它只查看已选窗口，附图仍需你勾选。引号里的搜索词和待输入文字不会触发指引。本地模式会保留问题并提示你选择「AI · 只指引」，不会自行调用模型。若必须确保只得到说明，请直接选这个模式。

已选「只指引」时，不会打开应用、切换窗口或传值。在其他 AI 模式里，明确分两步说「打开记事本，然后教我怎么保存」，仍需按原流程核对应用与窗口，后半句只提供指引。若同时要求「不要操作」，打开指令会在本机停止。

In a single-window AI task, type or say `Show me how to save` or `Draw a tree, do not act` for guidance on this request only. It uses the selected window and includes an image only if checked. Quoted search terms and text to type do not trigger guidance. Local mode keeps the question and suggests **AI · guide only** without calling a model. Choose that mode explicitly whenever you need instructions only.

With **AI · guide only** selected, Skydiving cannot open apps, switch windows or transfer results. In another AI mode, `open Notepad then show me how to save` keeps the normal app and window checks. Only the second step goes to the guide. Adding `do not act` stops the open command locally.

按 F8 改口时，如果改为询问步骤，点击「核对修改」会停止原任务，保留问题供你编辑。核对窗口后再开始即可，问题不会自动发送。

If you ask for guidance while revising with F8, **Review change** stops the original task and keeps your question in the task box. You can edit it and check the window before starting. Nothing is sent automatically.

单窗口会话默认只提供控件名称和位置，不读出周围输入框的值。勾选附图后，按需抓取所选窗口并复核控件树。发现密码控件、无法确认范围或界面在核对期间变化时停止。会话不接收全屏、任意按键、剪贴板或运行命令。对照弹窗里的应用和操作，仅在目标与内容均正确时批准。一次授权只适用于一次操作。

Control-only sessions supply control labels and bounds without surrounding field values. Optional images come from the selected window on demand. An unsafe or unverifiable control tree blocks sharing. Check the application and operation before approving. One approval covers one action. Full-display capture, arbitrary keys, clipboard access and command execution are unavailable over this channel.

开发验证时，在 `skydiving.exe` 和 `brain/` 旁放置 `cargo test --locked --manifest-path clients/Cargo.toml -p freefall-windows --test planner_http --no-run` 生成的测试程序，运行 `python clients/windows/tests/check_session.py PATH_TO_TEST_EXE`。该脚本只使用合成控件、合成图片和本机回环假模型。请在新的测试目录执行，不要覆盖现有文件。

To exercise the packaged transport, put the `planner_http` test executable next to a staged app and its `brain/` folder. Run `python clients/windows/tests/check_session.py PATH_TO_TEST_EXE` in a fresh fixture directory. The provider, images and controls are synthetic.

同一目录再跑 `python clients/windows/tests/check_local_tasks.py PATH_TO_TEST_EXE`。测试端需要 Pillow 和空闲的本地回环端口 11434 或 1234。它检查追问后只用新控件、出处摘录和逐笔回执。合成页面和笔画只在测试里生成。它不会调用真实模型、操作桌面或写入下载目录。

Run `python clients/windows/tests/check_local_tasks.py PATH_TO_TEST_EXE` with Pillow and a free loopback port (11434 or 1234) to check fresh controls after a question, source excerpts and per-stroke receipts. This test uses synthetic frames and does not exercise a real browser, desktop input or file delivery.

## 并行窗口 · Parallel windows

在写作页配置内置大脑，进入单窗口操作页，点「并行窗口」。可提前输入「一边在浏览器查价格，一边在记事本整理提纲」。为两到三项独立任务分别选窗、编辑和勾选，再核对模型与分享范围。每项最多 512 字。无需先开启附图。避免把前一步的结果交给另一路，依赖步骤应放在同一任务中。

每项使用独立的本机进程、控件表和回复通道。只显示经过核验的控件位置，每个按下和填写都单独批准。在对应卡片点「核对」后再批准，50 秒后失效。可单独暂停、停止，或点全部停止。保持 Skydiving 窗口在前台。切走或按 Esc 会要求停止整组，已经发出的动作无法撤回。目标被遮挡、有受保护内容或无法检查时，彩色指示光标可能隐藏。

Start the bundled service in Writing. Choose **Parallel** from window controls. Assign two or three independent requests to different windows, check each entry, then review the provider and scope. Each goal can have up to 512 characters. Review each press or fill in its own card. Reviews expire after 50 seconds. Keep Skydiving in front. Pause or stop individual tasks, or stop the group with Esc. Leaving Skydiving also stops the group. Indicators may be hidden if the target is occluded, protected or unverifiable. Stopping cannot undo an action already submitted. See the [protocol](../../protocol/parallel-windows.md).

## 打开本机应用 · Opening a local app

在执行模式输入 `打开 Word` 或 `open Chrome`。已打开时只匹配相应应用。目标尚未运行时，Skydiving 会在本机核对系统目录或 App Paths 和开始菜单中名称相符的安装记录。请在弹窗中核对完整路径，批准后还会再次核对文件与进程身份。每次启动都要单独批准，按 Esc 或切走会取消待处理的确认。只指引模式不启动程序。

仅支持指定安装位置、可离线验证签名及原始文件名的第三方图形程序。请用明确的应用名或程序名，不接受路径、命令参数或脚本。多个版本、安装位置不受支持、程序转交其他进程或结果不明时，请先核对是否已打开，再手动选窗。不要重复提交。停止无法撤销已发出的启动请求。

In execution mode, type `open Word` or `open Chrome`. If the program is closed, Skydiving checks the system directory or looks for matching local App Paths and Start menu entries. Verify the full path before approving each launch. Switching away or pressing Esc cancels a pending review. Guide mode never starts apps. Third-party GUI apps require a supported installation location, a locally verifiable signature and a matching original filename. Paths, arguments and scripts are refused. If verification fails or the program hands off to another process, check whether it opened and select its window manually. Stopping cannot undo a submitted launch.

如果“打开”或“切换到”匹配多个已打开的窗口，请保持 Skydiving 在前台。看到候选列表后，在 60 秒内从上方下拉框选择目标，再点一次原任务按钮。可以保留完整指令。程序会重新核对候选窗口和任务范围，窗口或设置有变化时会暂停本次提交。跨窗口传值仍需唯一的来源和目标。

If `open` or `switch to` matches several open windows, keep Skydiving in front. When the candidates appear, choose one from the dropdown and press the task button again within 60 seconds. Keep the original request. A change to the candidates or task settings stops that submission. Cross-window transfers still need a unique source and destination.

## Windows 本机识字 · On-device OCR

在本地指令模式选择窗口，输入 `本机识字` 或 `local ocr` 并核对授权。可见操作控件不足 3 个时，从所选窗口获取一帧，在本机识别中英文。预览只读，可用「清除」丢弃。控件充足时请用「读内容」。缺少识别器会提示，不下载语言包或改用云服务。Microsoft [Windows.Media.Ocr](https://learn.microsoft.com/en-us/uwp/api/windows.media.ocr?view=winrt-26100) 对桌面应用的正式支持限于有包标识的安装方式，便携版运行时按可用性尝试。

In Local mode select one window and enter `local ocr`. After approval the app uses a single window frame when fewer than three actionable controls are visible. It previews Chinese or English text locally. Choose Clear to discard. Use Read text for a window with sufficient controls. The portable build checks for an installed recognizer. Support may vary without MSIX package identity. No language packs are installed.

内置 AI 会话只有在同意本次附图时才可能发送同一帧的识别文字。模型只能把文字作为不可信的参考，不能按编号操作文字。只要分享过识别文字，后续每一步都要核对。即使图像识别失败，已获准的窗口图像仍可能发送。密码框、未知控件树、窗口变化或取消会阻止本轮分享。请先关闭私人内容。

For bundled AI sessions the image opt-in also covers OCR text from that frame. OCR is untrusted read-only evidence. All later actions in that task require review. A missing recognizer does not revoke image consent. A detected password field, unverifiable control tree, window change or cancellation blocks that observation. Close private content before sharing.

已装中英文 OCR 组件时的合成图片测试 · Synthetic test with installed Chinese or English OCR

~~~powershell
cargo test --locked --manifest-path clients/Cargo.toml -p freefall-windows --lib synthetic_ocr -- --ignored --nocapture
~~~

## 安全加固、16 步预算与画面新鲜度 · Confirmation hardening, 16-step budget & frame freshness

- **确认拒绝零竞争与高风险识别增强**：拒绝、超时或关闭确认弹窗时严格阻止后台收到批准信号；高风险按钮识别同时覆盖简体/繁体中文及英文驼峰复合词（如 `SendButton`、`DeleteAccount`、`SignOut`），关闭免确认若写盘失败会明确提醒。
- **重试指纹核验与 16 步任务预算**：模型重试复用缓存截图前先核对实时 16×16 亮度指纹防旧图；单窗口动作预算提升至 16 步（兼容旧版 `/v1/window` 服务端），补齐文件资源管理器、系统设置、终端、火狐、截图工具、便笺等常见中英文别名。

- **Race-free denial & stronger risk matching**: denying, timing out, or closing a confirmation dialog never sends approval to the worker thread; high-risk button detection covers Simplified/Traditional Chinese and camelCase/PascalCase English labels, and persistence failures on revoking auto-confirm are reported explicitly.
- **Live-fingerprint retry check & 16-step budget**: cached screenshots are reused on retries only when the live 16×16 luminance fingerprint is unchanged; single-window tasks support up to 16 actions (preserving backward compatibility with older `/v1/window` servers) and expand common Windows app aliases.

## 权限统一、画面感知与多模型预设 · Unified auto-confirm, frame sensing & model presets

- **全权模式（v37）**：设置页的「全权模式：执行任务时不再询问」默认关闭，空闲时确认一次风险后生效。开启后开始任务前的说明、读取窗口、高风险按钮、跨窗口传值、按位置点击拖动和并行任务的每一步都不再弹窗；仍核对目标窗口没变，密码框和危险系统命令仍不碰，Esc/停止随时有效。
- **统一权限与显式免确认**：设置页提供「允许免确认执行常规窗口操作」（默认关闭），仅空闲状态阅读风险并同意后生效，运行中关闭立即停机。跨窗口传值、视觉点击/拖动以及真实控件名命中高风险词（发送/删除/付款/转账/提交/发布等）的按钮永不免确认。
- **兼容模式任务期画面变化检测**：AI 勾选附图后仅在任务期复用单窗口 WGC 采集流（结束即关），通过本地 16×16 亮度指纹检测画面稳定、复用未变画面并把变化反馈写入轮次记录；连续 2 步无画面且无控件变化时自动停止，减少无效模型调用。
- **更多模型预设**：除 ChatGPT 订阅、DeepSeek、OpenRouter、Ollama、LM Studio 外，新增 OpenAI API、通义千问（DashScope）和豆包（火山方舟 Ark）直连预设。

- **Unified opt-in auto-confirm**: Settings → “Auto-confirm routine window actions” (off by default, requires idle modal risk acknowledgement; revoking while busy stops immediately). Cross-window transfers, visual pointer clicks/drags, and high-risk UIA buttons (send/delete/pay/transfer/submit/publish/format) always require confirmation.
- **Compatibility mode frame change detection**: Reuses one window-bound WGC stream during opted-in visual tasks (closed immediately on drop), runs local 16×16 luminance diffs for settle detection and retry cache reuse, and stops after 2 unchanged actions (`VisualStall`).
- **Additional model presets**: Added OpenAI API, Qwen (DashScope), and Doubao (Volcengine Ark) alongside ChatGPT plan, DeepSeek, OpenRouter, Ollama, and LM Studio.

## 自主路由、视觉接管与失败恢复 · Routing, visual gestures & recovery

- **自动打开与跨窗口路由**：支持 `打开记事本，然后输入「春游」`、`切换到「练习窗口」，再点击搜索按钮`、`从「窗口A」读取包含「春游」的文字，填到「B」的「关键词」`。记事本、画图、计算器只从系统目录启动。第三方程序须按上文核验。多窗口重名时列出候选供选择。
- **视觉定位与目标绑定键鼠**：本地支持 `接管点击`/`接管拖动`/`接管滚动`/`按键`（窗口千分比坐标 1–999，仅安全导航键）。AI 勾选「附窗口画面」后可在无标准控件窗口提议单步视觉操作，每步先在屏幕上框选目标并弹出确认，通过目标绑定的 `SendInput` 执行且拒绝用户按住修饰键时的输入。
- **多步骤失败恢复**：提交前失败或按钮后未出现新控件时，最多自动重规划 2 次；已提交或结果不确定的操作绝不自动重试。

- **App routing & cross-window transfer**: “open Notepad then type Spring”, “switch to Practice then click Search”, “from "A" read containing "Spring" fill into "B" field "Keyword"”. Lists all candidates when ambiguous.
- **Visual positioning & target-bound gestures**: Local (`point`, `drag`, `scroll`, `press`) and opted-in AI visual proposals (1–999 window thousandths). Every gesture highlights its target and requires explicit confirmation.
- **Pre-commit failure recovery**: Up to 2 bounded replan turns on pre-commit skips or no-transition clicks; committed/unconfirmed actions never auto-retry.

## 登录 ChatGPT · Sign in to ChatGPT

完整构建需包含下文的 brain 目录。打开「模型与快捷键」，选择「ChatGPT 订阅」再点「登录 ChatGPT」。首次会询问是否下载约 128 MB 的官方 Codex 组件。校验后通过系统浏览器授权，回到应用即可起草、整理内容或运行窗口任务。无需密钥或终端。实际额度和模型能力依账号而定。请先用虚构内容测试。

Build with the optional brain directory below. Choose **Settings → ChatGPT plan → Sign in to ChatGPT**. On first use the app asks before fetching and verifying the official Codex component (about 128 MB). Complete authorization in your browser. Writing and window tasks use your plan's Codex allowance. No API key or terminal is needed to sign in.

**跨窗口练习**　打开两个练习窗口。选第一个，在本地模式试“输入「春游」，然后点击搜索按钮，再读取结果”。选择结果后切换到第二个窗口，点击「填到窗口」。写入时会重新核对来源和空白目标。也可以「转写作」或确认后让 AI 整理。

**Transfer exercise**　Open two practice windows. In the first, use Local mode and enter “type Spring then click Search then read results”. Choose a result, select the second window and use the fill button. Review the source, destination and content. Source data expires after five minutes or when you close the panel.

[中文首页](../../README.zh-CN.md) · [English home](../../README.md) · [Privacy / 隐私](../../docs/PRIVACY.md)

Windows 和 Mac 在同一个仓库。Windows 使用 Rust 原生界面。当前提供源码，需自行编译。文字、单窗口练习和保存 Word 无需 Python 或语音模型。部分功能仍需在真实设备上验证。请先使用虚构数据。

This is an early native Windows client. Build from source on Windows 11 x64. Text, the practice window and document creation work independently of Python and voice files. Real-device validation is ongoing. Start with fictional content.

## 构建和自检 · Build and test

需要近期稳定版 Rust 的 MSVC x64 工具链、Visual Studio C++ 桌面构建工具和 Windows SDK。先在仓库根目录打开 PowerShell。首次运行 Cargo 会下载锁定的依赖。以下测试只操作自己的隐藏窗口与临时文件，不开麦，不读桌面，也不需要模型密钥。

Use a recent stable Rust x64 MSVC toolchain with the Visual Studio C++ desktop build tools and Windows SDK. Run from the repository root in PowerShell. Cargo downloads locked dependencies on first use. The test uses hidden controls and temporary files without microphone, screen or model access.

```powershell
cargo test --locked --manifest-path clients/Cargo.toml -p freefall-windows --test writer_preview
cargo build --release --locked --manifest-path clients/Cargo.toml -p freefall-windows --bin skydiving
```

也可以用 `clients\windows\scripts\verify_setup.ps1` 一次做完构建和自检。两条命令都成功后，双击 `clients\target\release\skydiving.exe`。本地编译的程序没有发行签名，遇到系统拦截请保留提示，勿关闭防护。After both commands succeed, open `clients\target\release\skydiving.exe`. Locally built binaries are unsigned. Leave system protections enabled.

## 先试一次 · Try the local exercise

1. 点击右下角悬浮窗，或按 Ctrl + Alt + S。选「单窗口操作」再点「练习窗口」。回主窗口刷新并选中练习窗口。
2. 选本地指令，输入 `输入「明天开会」，然后勾选「标记重点」，再点击搜索按钮`。保持主窗口在前，依次核对每一步，检查练习窗口的文字、勾选状态和结果。重试前点重置。
3. 写作页可直接输入正文，新建 TXT 或 DOCX，不覆盖已有文件。云模型需要用户自行配置。

Open the widget or press Ctrl + Alt + S. Choose **One window → Practice**. Return to the main window, refresh and select **Skydiving Practice**. In Local mode enter `type Meeting tomorrow then check Mark important then click Search`. Keep Skydiving in front. Confirm each step, verify the result and reset before repeating. On the writing page, edit text and save a new TXT or DOCX.

**等待窗口更新。** 重置后输入 `输入「春游」，然后点击搜索按钮，再点击查看结果按钮`。非空搜索会在约 700 毫秒后启用“查看结果”。后续操作等待控件列表稳定。按钮后若没有新的可用控件，程序会保守停止。按钮后的第一步需要确认，即使选择了自动填空。调用成功不能证明已保存或送达。

**Delayed updates.** Reset and try `type Spring then click Search then click View results`. A nonempty search enables View results after about 700 ms. The client waits for stable controls. Without a new control after a button it may stop. Review the step following a button even in auto-fill mode. Always verify the actual outcome.

## 模型和边界 · Models and limits

本地指令无需密钥。AI 模式可直连 ChatGPT 订阅、OpenAI API、DeepSeek、OpenRouter、通义千问（DashScope）、豆包（火山方舟 Ark）或已启动的本机 Ollama、LM Studio。选择 Skydiving · 8765 时，须另启可信本机服务，写作需支持 `writing.draft`，窗口规划需支持 `/v1/window`。只指引模式不点击，勾选附图后支持视觉框选指引。自动填空仅对本次空白输入框生效，应用可能自动提交；设置页显式开启「免确认执行常规窗口操作」后仅跳过同窗口常规低风险操作，高风险按钮、视觉点击/拖动与跨窗口传值永远逐步核对。默认不附图，启用后仅在任务期间按轮检测变化并发送选定窗口图像，在缺少标准控件时允许提议单步视觉点击、拖动或滚动（每步确认）。暂不提供连续视频或全局无约束接管。结果不明时检查目标，避免重复操作。

Use ChatGPT plan, OpenAI API, DeepSeek, OpenRouter, Qwen (DashScope), Doubao (Volcengine Ark), or locally running Ollama or LM Studio. Skydiving on port 8765 requires a separate trusted service with `writing.draft` for writing and `/v1/window` for window planning. Guide only never clicks and supports visual highlight boxes with images. Auto-fill applies to empty fields for one task; opted-in auto-confirm only skips routine low-risk in-window steps and never bypasses high-risk buttons, visual clicks/drags, or cross-window transfers. Optional images use a task-scoped window stream with local change detection and unlock reviewed single-step visual click/drag/scroll proposals when standard controls are unavailable. No continuous video or unbounded desktop takeover. Verify uncertain results before retrying.

## 可选内置规划 · Optional bundled planner

如需在单窗口任务内并行分析、按依赖合并结果，在干净的编译目录旁准备运行时。下列命令从仓库根目录运行，构建时需要 Python 3.12 与 pip。脚本核对固定 CPython 归档和 12 个 wheel 的 SHA-256。已有同名目录时请使用全新构建目录。启动时保留整个 `brain` 文件夹。

Run these PowerShell commands from the repository root with Python 3.12 and pip. Use a fresh build directory. The script checks the pinned runtime and wheels and refuses to overwrite an existing brain. Keep the folder alongside the EXE.

```powershell
$ErrorActionPreference = "Stop"
$builder = "clients/windows/packaging/portable_brain.py"
$cache = ".tools/win16"
New-Item -ItemType Directory -Path $cache
Invoke-WebRequest "https://github.com/astral-sh/python-build-standalone/releases/download/20261124/cpython-3.12.16%2B20261124-x86_64-pc-windows-msvc-install_only_stripped.tar.gz" -OutFile "$cache/python.tar.gz"
py -3.12 $builder --pins "$cache/pins.txt"
py -3.12 -m pip download --no-deps --only-binary=:all: --require-hashes --platform win_amd64 --python-version 3.12 --implementation cp --abi cp312 -r "$cache/pins.txt" -d "$cache/wheels"
py -3.12 $builder --stage clients/target/release
```

选择自己的模型并启动写作服务，在练习窗口选择“AI · 内置大脑，逐步核对”。此模式使用私有管道，按任务启停，无需另启 8765。分析可同时进行，实际操作逐步核对。任务、控件名和可选图像会交给所选模型，复合任务可能多次计费。

Configure your model and start the writing service. In Practice choose **AI · bundled planner, review**. Planning runs per task over private pipes without port 8765. Review each action. The model receives the goal, control names and any opted-in images. Parallel analysis can incur multiple charges.

## 可选中文语音 · Optional Mandarin dictation

另需 CMake 3.20+。下载 [whisper.cpp v1.9.6](https://github.com/ggml-org/whisper.cpp/archive/refs/tags/v1.9.6.tar.gz) 和 [Whisper Small Q5_1 多语言模型](https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-small-q5_1.bin)。先用 `Get-FileHash -Algorithm SHA256` 核对，解压源码到仓库内的 `.tools/whisper.cpp-1.9.6`。保留 [whisper.cpp](https://github.com/ggml-org/whisper.cpp/blob/v1.9.6/LICENSE) 和 [Whisper](https://github.com/openai/whisper/blob/main/LICENSE) 各自的许可。

Use CMake 3.20+ and the two downloads above. Verify SHA-256 before use and extract the source to `.tools/whisper.cpp-1.9.6`. Preserve the upstream licenses. The repository does not contain the model or prebuilt executables.

| File | SHA-256 |
| --- | --- |
| whisper.cpp-1.9.6.tar.gz | `7ab15dc88022d2425ad94dcffd8abbf1b6d7018089b4e48d6b40780738e0b445` |
| ggml-small-q5_1.bin | `ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb` |

```powershell
cmake -S clients/windows/speech -B .tools/speech-build -A x64 "-DWHISPER_DIR=$PWD/.tools/whisper.cpp-1.9.6"
cmake --build .tools/speech-build --config Release --target Speech
```

把 `.tools\speech-build\Release\Speech.exe` 和 `ggml-small-q5_1.bin` 放到 `skydiving.exe` 同一目录。按住 Ctrl + Alt + R 或悬浮窗麦克风，看到正在听再说话。新版语音助手支持实时字幕。松开后终稿在本机停留约 1.25 秒，可点“编辑”或按 Esc 取消。之后填入输入框并立即执行，和点按钮一样。旧版语音助手仍可在松手后整段识别。识别在本机运行，主动提交给模型的转写文字可能发往云端。

Windows on Arm 可选装同一源码的 ARM64 语音助手。在另一构建目录选择 ARM64 目标，沿用上表的源码、模型和许可。将 ARM64 产物命名为 `Speech-arm64.exe`，和原有 `Speech.exe` 并排放置。程序通过 [IsWow64Process2](https://learn.microsoft.com/windows/win32/api/wow64apiset/nf-wow64apiset-iswow64process2) 检测系统架构。ARM64 主机优先使用匹配的助手，缺少时保留原路径。只放 `Speech.exe` 的安装仍然可用。请分别用下方的合成音频检查两个文件。

On Windows on Arm, optionally build the same helper for ARM64 in a separate tree. Keep the same model and notices. Place the result beside `Speech.exe` as `Speech-arm64.exe`. The app prefers it on ARM64 hosts. Installations with only `Speech.exe` continue to work. Run the synthetic audio check below for each helper.

```powershell
cmake -S clients/windows/speech -B .tools/speech-build-arm64 -A ARM64 "-DWHISPER_DIR=$PWD/.tools/whisper.cpp-1.9.6" -DGGML_CPU_ARM_ARCH=armv8-a -DGGML_LLAMAFILE=OFF
cmake --build .tools/speech-build-arm64 --config Release --target Speech
```

Place the helper and model beside `skydiving.exe`. Hold Ctrl + Alt + R or the floating mic. Wait for Listening, then speak Mandarin. The new helper shows tentative captions. Release to preview the final text for about 1.25 seconds. Choose Edit or press Esc to cancel. Then it fills the request field and runs, as if you pressed the button. Older helpers still transcribe after release. Audio stays local. Submitted transcripts may go to a cloud provider.

任务显示“回答并继续”时，请在答复框输入补充内容。等待期间按语音快捷键会保留任务和已写的回答，麦克风保持关闭。要改做另一件事，先点停止或按 Esc。

When a task shows **Reply and resume**, type the missing detail in the reply box. Pressing the speech shortcut keeps the task and any typed reply in place. The microphone stays off. To start a different request, choose Stop or press Esc first.

### 本地语音回归 / Offline speech regression

使用本机合成的 8–25 秒普通话 WAV（16 kHz 单声道 PCM16），与模型同目录的 Speech.exe。仅检查时间、增量、终稿一致性和异常输入，不读麦克风，不打印正文。
Use a synthetic 8–25 second Mandarin WAV (16 kHz, mono PCM16) and Speech.exe next to its model. The test checks preview timing, final parity and invalid input without microphone access or transcript logging.

```powershell
python clients/windows/tests/check_speech_stream.py path/to/Speech.exe path/to/synthetic.wav
```

## 首次操作前改口与标注 · Corrections and guidance

使用内置大脑，在单窗口 AI 核对、未附图且尚未收到操作或确认请求时，可在 Skydiving 窗口点击“改口”或按 F8。输入修改或按住说话，点“核对修改”。只有同一目标重新核对成功才继续。最多填写一个空白框，操作前仍需单独批准。窗口切换、超时或执行过操作时请先检查现场，再输入完整的剩余步骤。只指引模式支持与控件编号绑定的标注，不输入文字或点击。详见[协议顺序](../../protocol/task-steering.md)。

In single-window review with the bundled service and images off, click Revise or press F8 in Skydiving before the first action or approval. Type the correction or hold to talk, then review it. At most one blank field can be filled after a separate approval. After a timeout, target change or prior action, inspect the result and enter the remaining request in full. Guide mode can annotate a control without typing or clicking.
