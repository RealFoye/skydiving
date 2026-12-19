# Windows 安装与自检 · Windows setup guide

Mac 请看 [Mac 安装与自检 / Mac setup guide](AGENT_START.md)。以下步骤只用于 Windows 11 x64。This page is for Windows 11 x64 only.

[中文](../README.zh-CN.md) · [English](../README.md) · [Windows 功能说明 / Windows client notes](../clients/windows/README.md) · [Privacy](PRIVACY.md)

写给替用户安装 Skydiving 的编程 Agent，人也可以照着做。按顺序执行；每一步都写了怎么算成功、失败了怎么办。命令在仓库根目录的 PowerShell 里运行。

For a coding agent installing Skydiving for a person (people can follow it too). Go in order. Each step says what success looks like and what to do when it fails. Run commands in PowerShell from the repository root.

## 规则 · Ground rules

- 安装 Rust、Visual Studio 生成工具这类会改动系统的操作，先说明要装什么、大概多大，等用户同意。不覆盖用户已有的全局规则或配置。
- 不关闭 Windows 安全中心、SmartScreen 或杀毒软件。第一次打开未签名程序时的“Windows 已保护你的电脑”提示，由用户本人决定是否“仍要运行”。
- 不读取密钥，不截屏、不录音、不操控其他应用，不发布或上传任何东西。模型、密钥、登录和真实操作都由用户本人在 App 里完成。

- Ask before anything that changes the system, such as installing Rust or the Visual Studio Build Tools. Say what and roughly how large, then wait for an OK. Do not overwrite existing global rules or configuration.
- Never turn off Windows Security, SmartScreen or antivirus. The first time the unsigned app opens, the user decides whether to choose “Run anyway”.
- Do not read keys, capture the screen, record audio, operate other apps, or publish or upload anything. Models, keys, sign-in and real actions are the user's, inside the app.

<a id="step-1"></a>
## 1. 先问清情况 · Ask first

开始前问用户：

1. 想**直接试用**（下载 GitHub 自动构建好的 `skydiving.exe`，不装开发工具），还是**从源码构建**（要装 Rust 和 Visual Studio 生成工具，约 5–8 GB）？
2. 从源码构建时，源码放在哪个文件夹？
3. 这台电脑上是否已经装了 Rust（`cargo`）和 Visual Studio 的 C++ 生成工具？没有的话，是否同意安装？

Ask the user: (1) try the prebuilt `skydiving.exe` from GitHub's automatic build (no developer tools), or build from source (Rust plus the Visual Studio Build Tools, about 5–8 GB); (2) for a source build, which folder to use; (3) whether Rust (`cargo`) and the Visual Studio C++ build tools are installed, and if not, whether you may install them.

**成功 · Success**：三个问题都有答案，用户同意了你的方案。直接试用的走第 2 步然后跳到第 7 步；从源码构建的跳过第 2 步。Each question is answered and the user agreed. For the prebuilt app do step 2, then step 7. For a source build skip step 2.

<a id="step-2"></a>
## 2. 直接试用：下载自动构建 · Prebuilt: download the automatic build

1. 用户登录 GitHub 后打开 https://github.com/RealFoye/skydiving/actions/workflows/check.yml 。
2. 点最上面一条绿色对勾、分支为 `main` 的运行记录，在页面底部 **Artifacts** 里下载 `skydiving-windows-x64`。
3. 解压到用户选的文件夹，得到 `skydiving.exe`。

Signed in to GitHub, open the workflow page above, pick the newest green run on `main`, download the `skydiving-windows-x64` artifact at the bottom, and unzip it to get `skydiving.exe`.

**成功 · Success**：文件夹里有 `skydiving.exe`。The folder has `skydiving.exe`.

**失败 · If not**：看不到 Artifacts：需要登录 GitHub；构建只保留 30 天，过期了就改走源码构建（第 3 步起）。No Artifacts section: sign in to GitHub. Builds are kept for 30 days; when none is left, build from source (step 3 on).

<a id="step-3"></a>
## 3. 检查环境 · Check the PC

```powershell
[Environment]::OSVersion.Version
cargo --version
rustc -vV
git --version
```

**成功 · Success**：版本号的 Build 不小于 22000（Windows 11）；有 `cargo`；`rustc -vV` 里 `host: x86_64-pc-windows-msvc`。没有 git 也可以（第 5 步用 ZIP）。Build 22000 or newer (Windows 11); `cargo` exists; `rustc -vV` shows `host: x86_64-pc-windows-msvc`. Git is optional (step 5 can use the ZIP).

**失败 · If not**：

- Build 小于 22000：不支持，停下并告诉用户。Older than Windows 11: unsupported; stop and tell the user.
- 没有 `cargo`：做第 4 步。No `cargo`: do step 4.
- host 不是 MSVC：`rustup default stable-x86_64-pc-windows-msvc`。Wrong host: switch to the MSVC toolchain with that command.

<a id="step-4"></a>
## 4. 安装开发工具（先问用户）· Install the toolchain (ask first)

只在用户同意后做。两条命令都会弹出安装界面或 UAC 提示，由用户本人点确认。Visual Studio 生成工具较大，可能要十几分钟。

Only with the user's OK. Both may show an installer or a UAC prompt for the user to approve. The Build Tools download is large and can take a while.

```powershell
winget install --id Rustlang.Rustup -e
winget install --id Microsoft.VisualStudio.2022.BuildTools -e --override "--wait --passive --add Microsoft.VisualStudio.Workload.VCTools --includeRecommended"
```

装完**关闭并重新打开 PowerShell**，再做第 3 步确认。Close and reopen PowerShell, then repeat step 3.

**失败 · If not**：没有 `winget`：请用户从 https://rustup.rs 和 https://visualstudio.microsoft.com/visual-cpp-build-tools/ 手动安装，生成工具里勾选“使用 C++ 的桌面开发”。No `winget`: have the user install from those two pages and select “Desktop development with C++”.

<a id="step-5"></a>
## 5. 获取源码 · Get the source

在用户选定的文件夹里运行。Run in the folder the user picked:

```powershell
git clone https://github.com/RealFoye/skydiving.git
cd skydiving
```

**成功 · Success**：当前目录里有 `clients\Cargo.toml` 和 `AGENTS.md`。The folder has `clients\Cargo.toml` and `AGENTS.md`.

**失败 · If not**：没有 git 时，从 https://github.com/RealFoye/skydiving 点 Code → Download ZIP，解压后进入含 `AGENTS.md` 的目录。目标位置已有同名目录时，问用户换个位置，不要删除已有内容。No git: download the ZIP and enter the folder that holds `AGENTS.md`. If the target exists, ask for another location; never delete it.

<a id="step-6"></a>
## 6. 构建并自检 · Build and verify

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File clients\windows\scripts\verify_setup.ps1
```

脚本依次检查系统和 Rust，构建 `clients\target\release\skydiving.exe`，再跑离线自检（只操作自己的隐藏窗口和临时文件，不开麦、不截屏、不用模型密钥）。首次构建要下载锁定的依赖，通常几分钟。`-ExecutionPolicy Bypass` 只对这一次运行有效，不改系统设置。

The script checks Windows and Rust, builds `clients\target\release\skydiving.exe`, then runs the offline self-check (its own hidden window and temporary files only; no microphone, screen or model key). The first build downloads locked dependencies. `-ExecutionPolicy Bypass` applies to this run only and changes no setting.

**成功 · Success**：最后一行是 `Windows build verified.`，退出码为 0。The last line is `Windows build verified.`, exit code 0.

**失败 · If not**：看以 `FAIL:` 开头的一行和下面的 `Fix:`，它会说明原因和办法。The `FAIL:` line and the `Fix:` line under it name the cause and the fix:

- 提到 `link.exe` 或 Windows SDK：回到第 4 步装 C++ 生成工具。Mentions `link.exe` or the Windows SDK: go back to step 4.
- 下载依赖失败：检查网络后重跑同一条命令。A download failed: check the network and run it again.
- 其他编译或自检错误：不要改源码去绕过，把最后 30 行输出告诉用户（先去掉其中的个人路径）。Any other failure: do not patch the source. Report the last 30 lines with personal paths removed.

<a id="step-7"></a>
## 7. 打开并先试一次 · Open it and try it

1. 双击 `skydiving.exe`（源码构建的在 `clients\target\release\`）。出现“Windows 已保护你的电脑”时，由用户本人点“更多信息 → 仍要运行”。Double-click `skydiving.exe`. If “Windows protected your PC” appears, the user chooses More info → Run anyway.
2. 按 Ctrl + Alt + S 或点右下角悬浮窗，选「单窗口操作」再点「练习窗口」。回主窗口刷新并选中练习窗口。Press Ctrl + Alt + S, choose **One window → Practice**, then refresh and select the practice window.
3. 选本地指令，输入 `输入「明天开会」，然后勾选「标记重点」，再点击搜索按钮`。这一步不需要模型和密钥。In Local mode enter `type Meeting tomorrow then check Mark important then click Search`. No model or key needed.
4. 想用 AI：由用户本人在「模型与快捷键」里选模型（DeepSeek、OpenRouter、通义千问、豆包、ChatGPT 订阅、本机 Ollama 等）并填密钥或登录。To use AI, the user picks a model under Models & shortcuts and enters a key or signs in.
5. 想让它执行时不再弹确认，可在设置页勾选「全权模式」（默认关闭，开启前会说明风险）。Full authority in Settings (off by default) skips the prompts during a task; it explains the risk first.

**成功 · Success**：练习窗口里出现“明天开会”、勾上“标记重点”并显示搜索结果。The practice window shows the text, the checked box and a search result.

<a id="step-8"></a>
## 8. 向用户汇报 · Report back

告诉用户：

1. 自检是否通过（贴出 `Windows build verified.` 或 `FAIL:` 那两行）；直接试用的说明下载的是哪次构建。
2. 程序在哪：`<源码目录>\clients\target\release\skydiving.exe`，或解压的位置。
3. 怎么打开：双击，或 `Start-Process <路径>`。
4. 第一件可以试的事：第 7 步的练习窗口。

Tell the user whether the check passed (quote `Windows build verified.` or the `FAIL:` lines) or which build was downloaded, where `skydiving.exe` is, how to open it, and the first thing to try (the practice window in step 7).

更多功能（并行窗口、内置大脑、本机中文语音、本机识字）和它们的构建方式见 [Windows 功能说明](../clients/windows/README.md)。More features and how to build them: [Windows client notes](../clients/windows/README.md).
