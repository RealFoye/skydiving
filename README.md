**English** · [简体中文](README.zh-CN.md)　　[Mac setup](docs/AGENT_START.md) · [Windows setup](docs/AGENT_START_WINDOWS.md) · [Privacy](docs/PRIVACY.md) · [Changelog](CHANGELOG.md)　　[![macOS and Windows source checks](https://github.com/RealFoye/skydiving/actions/workflows/check.yml/badge.svg?branch=main)](https://github.com/RealFoye/skydiving/actions/workflows/check.yml)

# Skydiving · An open-source alternative to OpenAI Skydive

**Speak or type a request in a floating window.** [Build for Mac](docs/AGENT_START.md) or try the [Windows 11 x64 preview](docs/AGENT_START_WINDOWS.md). On Mac, choose how much help you want.

| Let it act | Follow along | Preview first |
| --- | --- | --- |
| **Background** tries to stay out of your way. Enable **Take over** to let Skydiving use your mouse and keyboard. | **Show me** marks controls with outlines and arrows. You do the clicking. | **Rehearse** shows where it would click and what it would type without changing the target app. |

**macOS 14+ · v0.1.0-alpha · Build from source · MIT** · Chinese and English interface, cloud models or local Ollama.

**Windows preview** · Try a three-step task in the practice window, draft text or save a new Word document. Window images are optional. Download the automatic build from GitHub or build from source. [Setup and self-check](docs/AGENT_START_WINDOWS.md) · [Client notes](clients/windows/README.md)

Maintained by **RealFoye**. Built on [Freefall](https://github.com/walidboulanouar/freefall) v0.2.0 (MIT). This project is independent of OpenAI and Freefall. [Third-party notices](THIRD_PARTY_NOTICES.md)

![Skydiving floating bar with keyboard, settings and microphone controls](docs/media/skydiving.png)

## Install with your coding agent

<details>
<summary><b>Mac</b>: expand to copy a setup prompt for Codex, Claude Code or another coding agent on your Mac</summary>

> Install Skydiving from https://github.com/RealFoye/skydiving on this Mac. Ask me which folder to clone it into, then read AGENTS.md and docs/AGENT_START.md in the clone and follow them step by step. Check the macOS, Swift and Python versions first. Build with ./scripts/install.sh --isolated and verify with ./scripts/check.sh. Before anything that changes my settings, explain the plan and wait for my OK. Do not grant permissions, read keys, record the screen or microphone, operate other apps or publish anything. When done, tell me whether the check passed, where the app is, how to open it and the first thing to try.

</details>

<details>
<summary><b>Windows</b>: expand to copy a setup prompt for Codex, Claude Code or another coding agent on your Windows PC</summary>

> Install Skydiving from https://github.com/RealFoye/skydiving on this Windows PC. Read https://github.com/RealFoye/skydiving/blob/main/docs/AGENT_START_WINDOWS.md and AGENTS.md at the repository root, then follow them step by step. First ask whether I want the prebuilt app from the automatic build or a build from source. Before installing Rust or the Visual Studio Build Tools, say what and roughly how large, and wait for my OK. For a source build, build and verify with clients\windows\scripts\verify_setup.ps1. Do not turn off antivirus or SmartScreen, read keys, record the screen or microphone, operate other apps or publish anything. When done, tell me whether the check passed, where the app is, how to open it and the first thing to try.

</details>

Prefer to do it yourself? Follow the [Mac setup guide](docs/AGENT_START.md) or the [Windows setup guide](docs/AGENT_START_WINDOWS.md), or use the commands below.

## How does the Mac client choose the next step?

For screen tasks, Skydiving gives your chosen model the current screen and available controls. The model plans actions. The Mac client runs them in order and reports the results. The next round uses an updated view of the screen. Results depend on what the app exposes and whether the model can interpret images.

**Try a guided task.** Select **Show me** and ask “Where is the search field on this page?” Skydiving will try to point it out while you keep control of the mouse. To explore the interface without a key, start with the scripted Demo.

## Work in several windows

On Windows, see [Parallel windows](clients/windows/README.md). In Background on Mac, choose **Parallel tasks** in the floating bar or try “Look for picnic notes in Notes while checking next week in Calendar.” Assign two or three independent tasks to separate apps. Review the sharing scope before starting. Each numbered cursor is an indicator. Review every button press and fill. Pause or stop individual tasks, or press Esc twice to stop the group.

On Mac each selected app needs one eligible standard window. Windows can use separate windows of the same process while Skydiving stays in front. Parallel tasks use named controls without screen images, physical mouse or keyboard input. Keep dependent steps and transfers in a single sequential task. See [privacy and control](docs/PRIVACY.md) and the [parallel window protocol](protocol/parallel-windows.md).

## From a request to a draft

![Opening a WeChat draft from the floating bar to review the group and message](docs/media/walkthrough.gif)

*UI walkthrough with sample data. Click the left side of the bar to review details. Delivery requires a separate check of the recipient and message.* [English still](docs/media/preview-en.png)

Here are a few examples. WeChat, QQ, Word and Notes have dedicated local previews for Chinese requests.

| Say this in Chinese | What you can review |
| --- | --- |
| 微信在周末骑行群里发送一条消息说明天见 | A WeChat group named “周末骑行群” and the message “明天见”. Filling a draft requires one exact match in the chosen category. The flow stops if the chat cannot be verified. |
| 新建一个 Word 文档，输入明天上午九点开会 | A new Word draft containing “明天上午九点开会”. Edit the text before choosing **Create and open in Word**. |
| 在备忘录里用画笔画小猪 | A fixed pig illustration for a new Apple Notes attachment. In Take over mode a vision model selects the pen and draws the whole picture in a few turns, each stroke one real press, drag and release (Notes or Freeform on the Mac; you confirm once per drawing, or not at all under full authority). |

Multi-step requests can use earlier results. Independent text or screen analyses can run concurrently, while desktop inputs run in sequence. Parallel analysis can increase model usage. Other applications use the general desktop planner.

Offline tests cover the previews. Live WeChat and QQ delivery and drawing inside Notes still need device testing. Writing to an app depends on its version, permissions and the selected mode. If the result is unclear, check the app before trying again.

## Build on macOS

Use macOS 14 or later, Xcode or Command Line Tools with Swift 6, and Python 3.11+ or uv. Python 3.12 is recommended. The first build downloads dependencies.

```sh
git clone https://github.com/RealFoye/skydiving.git
cd skydiving
./scripts/install.sh
./scripts/check.sh
open app/build/Skydiving.app
```

Keep the source folder in place. The installer creates `.venv` there and updates `~/Library/Application Support/Skydiving/brain.json`. Already using another build? Follow the [isolated build guide](docs/AGENT_START.md).

![First-run guide in English](docs/media/guide-en.png)

1. **Try Demo first.** No key required. This scripted rehearsal previews actions without opening apps. Read the sharing disclosure and grant Screen Recording, Accessibility and Microphone permissions to Skydiving as needed.
2. **Pick a model.** For screen tasks, choose one that accepts images and tool calls. Settings include OpenRouter, OpenAI, Anthropic, Gemini, DeepSeek, local Ollama and ChatGPT. Choose **Sign in to ChatGPT** and authorize in your browser to use your Codex allowance. The app can download and verify the official helper on first use. Windows requires the optional bundled runtime. Features and costs vary by model and account.
3. **Talk or type.** Click the mic to start and again to finish, or hold your talk shortcut. Local Mandarin shows live captions. On release the final text shows for about 1.25 seconds, then it is sent. Choose Edit or press Esc to stop it. To confirm every time, turn on Review dictation before sending in Settings. The keyboard icon opens the command box. Change shortcuts in Settings → Shortcuts.
4. **Choose a mode.** Show me points to controls. Background tries to preserve focus. Take over uses your mouse and keyboard. Press Esc twice to stop actions.

## Install on Windows

**No developer tools:** signed in to GitHub, open the [automatic builds](https://github.com/RealFoye/skydiving/actions/workflows/check.yml), pick the newest passing run on `main`, download `skydiving-windows-x64` at the bottom of the page, unzip it and double-click `skydiving.exe`. The app is unsigned, so when Windows says it protected your PC, you decide whether to run it anyway. Each build is kept for 30 days.

**From source:** with Windows 11 x64, Rust (MSVC toolchain) and the Visual Studio 2022 Build Tools with “Desktop development with C++”, run in PowerShell:

```powershell
git clone https://github.com/RealFoye/skydiving.git
cd skydiving
powershell -NoProfile -ExecutionPolicy Bypass -File clients\windows\scripts\verify_setup.ps1
```

It succeeded when the last line is `Windows build verified.`; the app is `clients\target\release\skydiving.exe`. Start with the [practice window](docs/AGENT_START_WINDOWS.md#step-7), which needs no model or key.

## Privacy and limits

- **Close sensitive windows first.** A connected session can keep collecting images and UI text between tasks. Stopping actions or hiding the cursor can leave the session connected. Quit Skydiving to end sharing. Live mode may continuously transmit audio and images and incur charges.
- **Skydiving requires approval for sends, deletions, payments and pointer actions.** Reducing low-risk prompts affects ordinary named fields only. To never be asked, turn on Full authority in Settings (off by default): sends, deletions, payments and pointer actions then run at once, and only password fields and dangerous system commands stay off limits. Use disposable examples while evaluating the app.
- On-device Mandarin dictation requires macOS 26+, a supported device and language assets. Typing works without it. See [Voice that stays on your Mac](docs/AGENT_START.md#local-voice) for local Whisper. A cloud model may still receive the transcript.
- The Mac app has no notarized installer or automatic in-app updates. The [Windows preview](clients/windows/README.md) uses one selected window and optional local Mandarin voice files. See [privacy and storage](docs/PRIVACY.md).

[Development and testing](docs/AGENT_START.md#development) · [MIT license](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
