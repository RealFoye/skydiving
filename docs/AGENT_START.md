# Mac 安装与自检 · Mac setup guide

Windows 11 x64 请看 [Windows 源码预览 / Windows source preview](../clients/windows/README.md). The commands below are for macOS.

[中文](../README.zh-CN.md) · [English](../README.md) · [Privacy](PRIVACY.md)

写给替用户安装 Skydiving 的编程 Agent，人也可以照着做。按顺序执行；每一步都写了怎么算成功、失败了怎么办。

For a coding agent installing Skydiving for a person (people can follow it too). Go in order. Each step says what success looks like and what to do when it fails.

## 规则 · Ground rules

- 会改用户设置的操作（第 6 步的正式安装会写 `~/Library/Application Support/Skydiving/brain.json`），先说明方案，等用户同意。不覆盖用户已有的全局规则或配置。
- 不给终端授予辅助功能、屏幕录制或麦克风权限。系统权限、登录、选模型、输入密钥和真实操作，都由用户本人在 App 里完成。
- 不读取密钥，不截屏、不录音、不操控其他应用，不发布或上传任何东西。不要把日志或截图原样贴到网上。

- Ask before anything that changes the user's settings (the regular install in step 6 writes `~/Library/Application Support/Skydiving/brain.json`). Explain the plan and wait for an OK. Do not overwrite existing global rules or configuration.
- Never grant Accessibility, Screen Recording or Microphone access to a terminal. Permissions, sign-in, model choice, keys and real actions are the user's, inside the app.
- Do not read keys, capture the screen, record audio, operate other apps, or publish or upload anything. Do not post raw logs or screenshots.

<a id="step-1"></a>
## 1. 先问清情况 · Ask first

开始前问用户：

1. 源码放在哪个文件夹？（安装后不要移动它）
2. 这台 Mac 上是不是已经装过、正在运行 Skydiving？正在用就不要打断，先用第 4 步的隔离构建。
3. 只想先试试（隔离构建，不改任何设置），还是要正式使用（第 6 步，会改一个设置文件）？

Ask the user: where the source folder should live (it must stay there), whether Skydiving is already installed or running (do not interrupt it; use the isolated build first), and whether they only want a trial build or a regular install (step 6 changes one settings file).

**成功 · Success**：三个问题都有答案，并且用户同意了你的方案。Each question is answered and the user agreed to the plan.

<a id="step-2"></a>
## 2. 检查环境 · Check the Mac

```sh
sw_vers -productVersion
swift --version
python3 --version
command -v uv
```

**成功 · Success**：macOS 14 或更新；`swift --version` 显示 6.x 或更新；Python 3.11 或更新，或者有 `uv`。普通话本机听写另需 macOS 26+。macOS 14 or newer; Swift 6 or newer; Python 3.11+ or `uv`. On-device Mandarin dictation also needs macOS 26+.

**失败 · If not**：

- 没有 Swift 或版本太旧：请用户自己运行 `xcode-select --install` 安装或更新命令行工具（会弹系统窗口，由用户点）。No Swift 6: ask the user to run `xcode-select --install` (a system dialog they confirm).
- 没有 Python 3.11+：先问用户，再装 uv（https://docs.astral.sh/uv/）或用 python.org / Homebrew 的 Python。No Python 3.11+: ask, then install uv or a Python from python.org or Homebrew.
- macOS 低于 14：不支持，停下并告诉用户。Older than macOS 14: unsupported; stop and tell the user.

<a id="step-3"></a>
## 3. 获取源码 · Get the source

在用户选定的文件夹里运行。Run in the folder the user picked:

```sh
git clone https://github.com/RealFoye/skydiving.git
cd skydiving
```

**成功 · Success**：当前目录里有 `pyproject.toml`、`scripts/install.sh` 和 `AGENTS.md`。The folder has `pyproject.toml`, `scripts/install.sh` and `AGENTS.md`.

**失败 · If not**：没有 git 时，从 https://github.com/RealFoye/skydiving 点 Code → Download ZIP，解压后进入含 `pyproject.toml` 的目录。目标文件夹已有同名目录时，问用户换个位置，不要删除已有内容。No git: download the ZIP from the repository page and enter the folder that holds `pyproject.toml`. If the target already exists, ask for another location; never delete it.

<a id="step-4"></a>
## 4. 隔离构建 · Isolated build

```sh
./scripts/install.sh --isolated
```

`--isolated` 只在当前目录里建 `.venv` 和 `app/build`，不改用户已有的设置。首次构建要联网下载依赖，通常一到几分钟。`--minimal` 可跳过可选的 ONNX 语音依赖；设置 `SKYDIVING_PYTHON` 为解释器的绝对路径，可在**全新**目录里优先用它而不用 uv。

`--isolated` builds `.venv` and `app/build` inside this folder only and leaves the user's settings alone. The first build downloads pinned dependencies and usually takes one to a few minutes. `--minimal` skips optional ONNX speech packages. Set `SKYDIVING_PYTHON` to an absolute interpreter path to prefer it over uv in a **fresh** folder.

**成功 · Success**：最后几行是 `==> Ready in … s` 和 `built …/app/build/Skydiving.app`，退出码为 0。The output ends with `==> Ready in … s` and `built …/app/build/Skydiving.app`, exit code 0.

**失败 · If not**：看以 `error:` 开头的那一行，它会说明原因。The line starting with `error:` names the cause:

- `Swift 6 or newer is needed` 或 `Swift is missing`：回到第 2 步更新命令行工具。Go back to step 2.
- `Python 3.11 or newer is missing`：回到第 2 步装 Python 或 uv。Go back to step 2.
- 下载依赖失败：检查网络后重跑同一条命令。Dependency download failed: check the network and run the same command again.
- 其他编译错误：不要改源码去绕过，把最后 30 行输出原样告诉用户（先去掉其中的个人路径）。Any other build error: do not patch the source to get past it. Report the last 30 lines to the user, with personal paths removed.

<a id="step-5"></a>
## 5. 自检 · Verify

```sh
./scripts/check.sh
```

它只做静态检查：版本一致、许可文件齐全、App 签名有效、两种语言的系统权限说明都在。不截屏、不弹权限窗口、不调用模型。It runs static checks only: versions match, notices are present, the app signature verifies and both permission-prompt translations exist. No capture, no permission dialogs, no model calls.

**成功 · Success**：最后一行是 `Local installation verified.`，退出码为 0。The last line is `Local installation verified.`, exit code 0.

**失败 · If not**：

- `Source and installed versions differ`：重跑第 4 步。Run step 4 again.
- `codesign` 报错或找不到 `app/build/Skydiving.app`：第 4 步没有成功，回去看它的输出。The build in step 4 did not finish; check its output.
- `Missing notice`：源码不完整，重新获取（第 3 步）。The source is incomplete; get it again (step 3).

<a id="step-6"></a>
## 6. 正式安装（先问用户）· Regular install (ask first)

只在用户同意后做。先请用户退出正在运行的其他 Skydiving。一份安装对应一个服务路径；移动源码后要在新位置重新安装。

Only with the user's OK. Ask them to quit any other running copy of Skydiving first. One install maps to one service path; reinstall after moving the folder.

```sh
./scripts/install.sh
./scripts/check.sh
```

**成功 · Success**：输出里有 `recorded in …/Skydiving/brain.json`，自检最后一行是 `Local installation verified.`。The output shows `recorded in …/Skydiving/brain.json` and the check ends with `Local installation verified.`

**失败 · If not**：按第 4、5 步的办法处理。默认是本机临时签名，重新构建后可能要在“系统设置 → 隐私与安全性”里重新确认权限，由用户本人操作。Handle as in steps 4 and 5. Builds are ad-hoc signed, so after a rebuild the user may need to re-approve permissions in System Settings → Privacy & Security.

<a id="step-7"></a>
## 7. 向用户汇报 · Report back

告诉用户：

1. 自检是否通过（贴出最后一行）。
2. App 在哪：`<源码目录>/app/build/Skydiving.app`。
3. 怎么打开：`open app/build/Skydiving.app`，或在访达里双击。首次打开时由用户本人阅读共享说明、授予权限。
4. 第一件可以试的事：在首次设置里选 **Demo** 模型（不要密钥），工作方式选“演练”，输入“打开计算器”，看它列出计划但不真的操作。

Tell the user whether the check passed (quote the last line), where the app is (`<source folder>/app/build/Skydiving.app`), how to open it (`open app/build/Skydiving.app` or double-click; they read the disclosure and grant permissions themselves), and the first thing to try: pick the **Demo** model during setup (no key), choose Rehearse, and type “Open Calculator” to see a plan without any real action.

## 可选的离线演练 · Optional offline check

图形登录状态下，在空闲的 Mac 上从新构建的应用运行自检。每次用新的空目录。以下命令只使用样例数据、回环端口和灰色图像，不调用在线模型，不操作微信、Word 或备忘录。目录中留下自检日志、界面样例及两个输出文件，供本机查看。

In a logged-in desktop session, use a fresh output directory. This runs an isolated Demo with synthetic frames. It checks the disclosure gate, starts the service beside this build and exercises document, illustration and draft code. It does not validate real app automation or microphone quality.

```sh
out="$(mktemp -d)"
open -g -n -W "$PWD/app/build/Skydiving.app" --args --self-test "$out"
cat "$out/result.json"
```

确认 `ok`、`disclosure_gate_held` 为 `true`，`demo` 为 `done`，`planned_steps` 大于 0，`brain_executable` 位于本次安装的 `.venv`。检查 `meeting.docx`、`meeting.txt` 与 `pig.png`。结果包含本机路径，请勿直接上传。

Look for `ok: true`, `demo: done`, a positive step count, a local interpreter and all six `local_workflows` (DOCX, PNG, message draft, UTF-8 text, draft guard and interruption review). Keep the receipt private because it includes local paths.

## 使用提示 · Using this build

首次建议选择 Demo。若只看见计划，检查是否使用了演练模式。后台打开的应用可能没有切到前台。服务不可用时先检查 Python 环境与本地端口 8765，避免误用另一份服务。

Start with Demo. Rehearsal does not execute commands. In Background, the target window can remain behind your active app. If a service is already listening on port 8765, confirm that it belongs to this installation before connecting.

<a id="local-voice"></a>
## 本机语音 · Voice that stays on your Mac

优先尝试“设置 → 说话与朗读”中的本机普通话。若使用独立 Whisper 服务，需自行准备兼容的多语言模型和 `whisper-server`，绑定 `127.0.0.1`，端口 `8178`，接口 `/v1/audio/transcriptions`。在设置中选择本机 Whisper，关闭实时模式。下面示例假设本地已有程序及模型。

For the separate Whisper option, supply a compatible local multilingual model and a whisper.cpp server. With the binary on PATH and a model in the current directory, start the loopback service as follows. Choose local Whisper under Voice and keep Live off. Your selected model may still receive the transcript.

```sh
whisper-server --host 127.0.0.1 --port 8178 --inference-path /v1/audio/transcriptions -l auto -m ./ggml-base.bin
```

<a id="development"></a>
## 开发 · Development

```sh
make test
```

公开源码的 Makefile 在已有虚拟环境中安装测试依赖，再跑 Python 和 Swift 测试。只有 Command Line Tools 的 Mac 请使用 `app/scripts/test.sh`，检查实际执行的测试数量。真实密钥串、辅助功能及设备相关检查有单独的启用条件。测试里包含隐私扫描：被 Git 跟踪的文本文件里不能有个人路径、个人邮箱或真实密钥。

The source archive's test target installs the dev extra, then runs pytest and the Swift testing wrapper. Check the test counts. Some hardware, keychain or permission-dependent tests are opt-in. The tests include a privacy scan: no personal paths, personal emails or real keys in tracked text files. The app code lives in `app/Sources`, the service in `src/freefall` and the wire schema in `protocol/freefall-protocol.v1.json`. Keep protocol and module names stable when changing display copy.
