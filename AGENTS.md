# For coding agents · 给编程 Agent

**Installing on Windows 11 x64?** Follow [docs/AGENT_START_WINDOWS.md](docs/AGENT_START_WINDOWS.md) step by step: a prebuilt download, or a source build checked by `clients/windows/scripts/verify_setup.ps1`. 在 Windows 上安装请按 [docs/AGENT_START_WINDOWS.md](docs/AGENT_START_WINDOWS.md) 一步步做。下面的 Mac 安装步骤不适用于 Windows。

**Installing Skydiving for someone on Mac?** Follow [docs/AGENT_START.md](docs/AGENT_START.md) step by step. Each step says what success looks like and what to do when it fails.

**替别人安装 Skydiving？** 按 [docs/AGENT_START.md](docs/AGENT_START.md) 一步步做，每一步都写了怎么算成功、失败了怎么办。

## Rules · 规则

- Ask the user before anything that changes their settings. The regular install writes `~/Library/Application Support/Skydiving/brain.json`; `./scripts/install.sh --isolated` does not.
- Never grant Accessibility, Screen Recording or Microphone access to a terminal. Permissions, sign-in, model choice and keys belong to the user, inside the app.
- Do not read keys, capture the screen, record audio, operate other apps, or publish anything for the user.
- Finish by reporting whether `./scripts/check.sh` (Windows: `verify_setup.ps1`) passed, where the app is, how to open it and the first thing to try.

- 会改用户设置的操作先问用户。正式安装会写 `~/Library/Application Support/Skydiving/brain.json`，`./scripts/install.sh --isolated` 不会。
- 不给终端开辅助功能、屏幕录制或麦克风权限。权限、登录、选模型和密钥都由用户本人在 App 里处理。
- 不读取密钥，不截屏、不录音、不操控其他应用，不替用户发布任何东西。
- 最后汇报 `./scripts/check.sh`（Windows 是 `verify_setup.ps1`）是否通过、App 在哪、怎么打开、第一件可以试的事。

## Changing the code · 改代码

- Swift app: `app/Sources` (modules `FreefallApp`, `FreefallClient`, `FreefallCore`). Python service: `src/freefall`. Wire schema: `protocol/freefall-protocol.v1.json`. The internal names come from Freefall; keep them stable.
- Tests: `make test`, or `.venv/bin/python -m pytest -p no:cacheprovider` and `app/scripts/test.sh` (on a Mac with only the Command Line Tools, plain `swift test` runs no tests).
- Every user-facing string is a pair: `tr("中文", "English")`. Change both.
- New rules or features come with a regression test. Do not loosen a test or a check to make it pass.
