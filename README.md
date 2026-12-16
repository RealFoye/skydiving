**English** · [简体中文](README.zh-CN.md)　　[Agent setup guide](docs/AGENT_START.md) · [Privacy](docs/PRIVACY.md) · [Changelog](CHANGELOG.md)

![Skydiving floating bar and parachute](docs/media/skydiving.png)

# Skydiving — An open-source alternative to OpenAI Skydive

Tell your Mac what you want to do. Skydiving can read the screen, point out a control or take an action. Ask “Where is the search field?” to get a visual cue, or “Open Calculator” to launch an app.

**macOS 14+ · v0.1.0-alpha · Build from source · MIT**

A Chinese-first desktop assistant for the Mac, in its interface and by voice. It reads the screen, clicks and types in your apps or just points the way, and asks before sends, deletes and payments by default. Use DeepSeek, OpenAI, Anthropic, Gemini, a ChatGPT plan or local Ollama. Maintained by **RealFoye**. Built on [Freefall](https://github.com/walidboulanouar/freefall) v0.2.0 (MIT); see [third-party notices](THIRD_PARTY_NOTICES.md). An independent project, not affiliated with OpenAI or the Freefall project.

## Install with your coding agent

Paste this into Codex, Claude Code, Antigravity or another coding agent on your Mac:

> Install Skydiving from https://github.com/RealFoye/skydiving on this Mac. Ask me which folder to clone it into, then read AGENTS.md and docs/AGENT_START.md in the clone and follow them step by step. Check the macOS, Swift and Python versions first. Build with ./scripts/install.sh --isolated and verify with ./scripts/check.sh. Before anything that changes my settings, explain the plan and wait for my OK. Do not grant permissions, read keys, record the screen or microphone, operate other apps or publish anything. When done, tell me whether the check passed, where the app is, how to open it and the first thing to try.

The [agent setup guide](docs/AGENT_START.md) lists every step with what success looks like and what to do when it fails.

## From a request to a draft

![A walkthrough of the floating bar and WeChat draft review](docs/media/walkthrough.gif)

*UI walkthrough with sample data. Click the left side of the bar to review details. The dedicated WeChat flow leaves sending to you.* [English still](docs/media/preview-en.png)

These are a few examples, not the full list: describe a task in your own words and it will try it in most apps. WeChat, Word and Notes also get a dedicated draft review.

| Try this | What to expect |
| --- | --- |
| Where is the search field on this page? | Show me marks the spot on screen without moving your mouse. |
| Open Calculator | Background mode can launch the app behind your current window. Rehearse only previews the plan. |
| `新建一个 Word 文档，输入明天上午九点开会` | Review a Chinese meeting reminder, then create a fresh DOCX and open it in Microsoft Word for Mac. |
| `微信在周末骑行群里发送一条消息说明天见` | Check the group and message. Ask Skydiving to find an exact group match and fill a draft. Ambiguous or unreadable results stop the flow. |
| `在备忘录里用画笔画小猪` | Preview a built-in pig illustration for a new Apple Notes attachment. This is a fixed PNG with no editable brush strokes. |

The draft shortcuts above use Chinese phrases. Results depend on the installed app and the controls it exposes. If a result is unclear, check the target app before trying again.

## Install it yourself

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
2. **Pick a model.** For screen tasks, choose one that accepts images and tool calls. Settings include OpenRouter, OpenAI, Anthropic, Gemini, DeepSeek, local Ollama and a ChatGPT option via your own signed-in Codex CLI. Features and costs vary by model and account.
3. **Talk or type.** Click the mic to start and again to finish, or hold your talk shortcut and release to send. The keyboard icon opens the command box. Change shortcuts in Settings → Shortcuts.
4. **Choose a mode.** Show me points to controls. Background tries to preserve focus. Take over uses your mouse and keyboard. Press Esc twice to stop actions.

## Privacy and limits

- **Close sensitive windows first.** A connected session can keep collecting images and UI text between tasks. Stopping actions or hiding the cursor can leave the session connected. Quit Skydiving to end sharing. Live mode may continuously transmit audio and images and incur charges.
- **Keep confirmations on.** Opting out persists across restarts and may allow unintended sends, deletions or payments. Use disposable examples while evaluating the app.
- On-device Mandarin dictation requires macOS 26+, a supported device and language assets. Typing works without it. See [Voice that stays on your Mac](docs/AGENT_START.md#local-voice) for local Whisper. A cloud model may still receive the transcript.
- This early macOS release has no Windows GUI, notarized installer or automatic in-app updates. See [privacy and storage](docs/PRIVACY.md) for details.

[Development and testing](docs/AGENT_START.md#development) · [MIT license](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
