# 安装与自检 · Build and verify

[中文](../README_CN.md) · [English](../README.md) · [Privacy](PRIVACY.md)

## 先确认环境 · Prerequisites

macOS 14+，Swift 6，Python 3.11+ 或 uv。建议 Python 3.12。项目使用 Swift 6 工具链和 Swift 5 语言模式。首次构建需要网络下载依赖。普通话本机听写需要 macOS 26+ 与可用的语言资源。旧系统可先用文字。

The source tree contains a Swift macOS client and a Python service. Run commands from the root, with the source folder in its permanent location. Python 3.12 is the recommended interpreter. First-time builds download pinned dependencies.

```sh
sw_vers -productVersion
swift --version
python3 --version
./scripts/install.sh --isolated
./scripts/check.sh
```

- `--isolated` 在当前目录构建，不更新用户已有的服务路径。隔离构建仍会使用当前目录的 `.venv` 与 `app/build`。请使用一份新解压的源码。Use a fresh copy. This flag skips the per-user service pointer, but reuses build files in this directory.
- `--brain` 只安装服务，用 `./scripts/check.sh --brain` 验证。`--minimal` 跳过可选的 ONNX 语音依赖。Set `SKYDIVING_PYTHON` to an absolute interpreter path to prefer it over uv in a **fresh** directory.
- 脚本不会申请系统权限。不要给终端授予辅助功能或录屏权限。首次打开应用、同意共享、选择模型、输入凭证和实际操作由使用者决定。Let the user handle sign-in, permissions, model selection and real actions. Do not post personal logs or screenshots.

## 可选的离线演练 · Optional offline check

图形登录状态下，在空闲的 Mac 上从新构建的应用运行自检。每次用新的空目录。以下命令只使用样例数据、回环端口和灰色图像，不调用在线模型，不操作微信、Word 或备忘录。目录中留下自检日志、界面样例及两个输出文件，供本机查看。

In a logged-in desktop session, use a fresh output directory. This runs an isolated Demo with synthetic frames. It checks the disclosure gate, starts the service beside this build and exercises document, illustration and draft code. It does not validate real app automation or microphone quality.

```sh
out="$(mktemp -d)"
open -g -n -W "$PWD/app/build/Skydiving.app" --args --self-test "$out"
cat "$out/result.json"
```

确认 `ok`、`disclosure_gate_held` 为 `true`，`demo` 为 `done`，`planned_steps` 大于 0，`brain_executable` 位于本次安装的 `.venv`。检查 `meeting.docx` 与 `pig.png`。结果包含本机路径，请勿直接上传。

Look for `ok: true`, `demo: done`, a positive step count, a local interpreter and the three `local_workflows`. Keep the receipt private because it includes local paths.

## 正式使用此副本 · Use this build

关闭旧版本后运行。一份安装对应一个服务路径。移动源码后需在新目录重新安装。默认使用本机临时签名，重新构建可能需要重新确认 macOS 权限。没有在线安装器或自动更新。

Quit other copies first. A regular install replaces the per-user service pointer at `~/Library/Application Support/Skydiving/brain.json`. Keep this checkout in place. Ad-hoc signatures can change on rebuild. Recheck permissions for this app if necessary.

```sh
./scripts/install.sh
./scripts/check.sh
open app/build/Skydiving.app
```

首次建议选择 Demo。若只看见计划，检查是否使用了演练模式。后台打开的应用可能没有切到前台。服务不可用时先检查 Python 环境与本地端口 8765，避免误用另一份服务。

Start with Demo. Rehearsal does not execute commands. In Background, the target window can remain behind your active app. If a service is already listening on port 8765, confirm that it belongs to this installation before connecting.

<a id="local-voice"></a>
## 本机语音 · Voice that stays on your Mac

优先尝试“设置 → 说话与朗读”中的本机普通话。若使用独立 Whisper 服务，需自行准备兼容的多语言模型和 `whisper-server`，绑定 `127.0.0.1`，端口 `8178`，接口 `/v1/audio/transcriptions`。在设置中选择本机 Whisper，关闭实时模式。下面示例假设本地已有程序及模型。

For the separate Whisper option, supply a compatible local multilingual model and a whisper.cpp server. With the binary on PATH and a model in the current directory, start the loopback service as follows. Choose local Whisper under Voice and keep Live off. Your selected model may still receive the transcript.

```sh
whisper-server --host 127.0.0.1 --port 8178 --inference-path /v1/audio/transcriptions -l auto -m ./ggml-base.bin
```

## 开发 · Development

```sh
make test
```

公开源码的 Makefile 在已有虚拟环境中安装测试依赖，再跑 Python 和 Swift 测试。只有 Command Line Tools 的 Mac 请使用 `app/scripts/test.sh`，检查实际执行的测试数量。真实密钥串、辅助功能及设备相关检查有单独的启用条件。

The source archive's test target installs the dev extra, then runs pytest and the Swift testing wrapper. Check the test counts. Some hardware, keychain or permission-dependent tests are opt-in. The app code lives in `app/Sources`, the service in `src/freefall` and the wire schema in `protocol/freefall-protocol.v1.json`. Keep protocol and module names stable when changing display copy.
