# Skydiving for Windows · Windows 11 x64 源码预览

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

两条命令都成功后，双击 `clients\target\release\skydiving.exe`。本地编译的程序没有发行签名，遇到系统拦截请保留提示，勿关闭防护。After both commands succeed, open `clients\target\release\skydiving.exe`. Locally built binaries are unsigned. Leave system protections enabled.

## 先试一次 · Try the local exercise

1. 点击右下角悬浮窗，或按 Ctrl + Alt + S。选「单窗口操作」再点「练习窗口」。回主窗口刷新并选中练习窗口。
2. 选本地指令，输入 `输入「明天开会」，然后勾选「标记重点」，再点击搜索按钮`。保持主窗口在前，依次核对每一步，检查练习窗口的文字、勾选状态和结果。重试前点重置。
3. 写作页可直接输入正文，新建 TXT 或 DOCX，不覆盖已有文件。云模型需要用户自行配置。

Open the widget or press Ctrl + Alt + S. Choose **One window → Practice**. Return to the main window, refresh and select **Skydiving Practice**. In Local mode enter `type Meeting tomorrow then check Mark important then click Search`. Keep Skydiving in front. Confirm each step, verify the result and reset before repeating. On the writing page, edit text and save a new TXT or DOCX.

**等待窗口更新。** 重置后输入 `输入「春游」，然后点击搜索按钮，再点击查看结果按钮`。非空搜索会在约 700 毫秒后启用“查看结果”。后续操作等待控件列表稳定。按钮后若没有新的可用控件，程序会保守停止。按钮后的第一步需要确认，即使选择了自动填空。调用成功不能证明已保存或送达。

**Delayed updates.** Reset and try `type Spring then click Search then click View results`. A nonempty search enables View results after about 700 ms. The client waits for stable controls. Without a new control after a button it may stop. Review the step following a button even in auto-fill mode. Always verify the actual outcome.

## 模型和边界 · Models and limits

本地指令无需密钥。AI 模式可直连 DeepSeek、OpenRouter 或已启动的本机 Ollama、LM Studio。选择 Skydiving · 8765 时，须另启可信本机服务，写作需支持 `writing.draft`，窗口规划需支持 `/v1/window`。只指引模式不点击。自动填空仅对本次空白输入框生效，应用可能自动提交。其他操作逐步核对。默认不附图，启用后按轮发送选定窗口图像。暂不提供 Mac 的全局接管、连续视频或画布绘制。结果不明时检查目标，避免重复操作。

Use DeepSeek, OpenRouter, or locally running Ollama or LM Studio. Skydiving on port 8765 requires a separate trusted service with `writing.draft` for writing and `/v1/window` for window planning. Guide only never clicks. Auto-fill applies to empty fields for one task. Apps may submit automatically. Other actions require review. Optional images share the selected window per turn. No desktop takeover, continuous video or canvas drawing in this preview. Verify uncertain results before retrying.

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

把 `.tools\speech-build\Release\Speech.exe` 和 `ggml-small-q5_1.bin` 放到 `skydiving.exe` 同一目录。按住 Ctrl + Alt + R，看到正在听再说话，松开后校对文字。识别在本机运行，主动提交给模型的转写文字可能发往云端。

Place the helper and model beside `skydiving.exe`. Hold Ctrl + Alt + R, wait for Listening, speak Mandarin, release and review. Audio stays local. Submitted transcripts may go to a cloud provider.
