# Changelog · 更新记录

## Unreleased · 未发布

- 绘图测试现在会等整批指令回执到齐，再按顺序核对指令和画面。每批最多等 20 秒，超时会报告收到和应收的回执数量。没有改变应用的绘图速度。
- 中英文首页按“替你做、带你做、先演练”介绍四种模式，链接到 main 分支的自动检查，标明示例中哪些环节经过离线验证。
- README 开头先讲 Skydiving 自己的功能，再注明底座是 Freefall（MIT），“创建和维护”改为“维护”；App 的版权行和“关于”页同样注明。
- `LICENSE` 改为标准 MIT 全文，列出 Freefall contributors 和 RealFoye 两行版权，方便 GitHub 识别许可证。
- “交给你的 Agent 安装”移到 README 前部并写明仓库地址；新增根目录 `AGENTS.md`；安装说明逐步写明成功标志和失败处理，改设置前先问用户。
- 中文 README 改名为 `README.zh-CN.md`。
- 测试会扫描被跟踪的文本文件，确认没有个人路径、个人邮箱或真实密钥。
- GitHub 上的源码检查（macOS 上从源码安装、自检、跑 Python 和 Swift 测试）改为每次推送到 main 和每个 PR 自动运行。

### English

- Drawing tests now wait up to 20 seconds per batch and check replies in order before inspecting the overlay. A timeout reports the received and expected counts. Drawing in the app is unchanged.
- Both READMEs now explain when to use the four modes, link to the checks on main and distinguish offline previews from actions in other apps.
- The README opens with what Skydiving adds, then credits Freefall (MIT) as its base and says “maintained by”; so do the app's copyright line and About page.
- `LICENSE` is the plain MIT text with two copyright lines (Freefall contributors and RealFoye), so GitHub can detect it.
- The agent install prompt moved near the top of the README with the repository URL; a root `AGENTS.md` was added; the setup guide gives success checks and failure handling for every step and asks before changing settings.
- The Chinese README is now `README.zh-CN.md`.
- Tests scan tracked text files for personal paths, personal emails and real keys.
- The GitHub source check (install from source, self-check, Python and Swift tests on macOS) now runs on every push to main and every pull request.

## 0.1.0-alpha · 2026-12-16 · First public source release / 首次公开源码

- 中英文引导、悬浮窗、可配置快捷键。助手光标在操作或指引时出现。
- 支持本机普通话听写、模型选择和四种工作模式。免确认执行需单独接受风险。
- Word 新文档、小猪插图与微信草稿均可从悬浮窗查看。专用微信流程保留手动发送。
- 从源码安装，附静态检查和隔离演练。使用独立数据目录，不自动迁移旧的任务、语音模型与记忆。
- 仅 macOS。未提供 Windows 图形版、经过公证的安装包或应用内自动更新。

### English

- Bilingual setup, floating bar, configurable shortcuts and an action-only assistant cursor.
- On-device Mandarin dictation on supported Macs, provider selection, four working modes and a separate opt-in for skipping confirmations.
- Review new Word documents, a preset Notes illustration and WeChat drafts from the bar. The WeChat shortcut leaves sending to the user.
- Source installer, static checks and isolated rehearsal. Separate data directory with no automatic migration of old tasks, models or memory.
- macOS only. Windows GUI, notarized installer and automatic updates are unavailable in this preview.
