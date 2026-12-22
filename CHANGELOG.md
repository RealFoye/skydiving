# Changelog · 更新记录

## Unreleased · 未发布

### v72 · 2026-12-21

Windows 全桌面接管重构（「拆笼并轨」），接入与 Mac 同构的完整共享 `/v1/session` 通道（原单窗口隐私模式与并行通道保持不变）：
- **共享大脑放开完整全桌面通道**：新增 `DesktopSession`（`src/freefall/server/desktop_session.py`），直接继承 `Session` 支持 `capture="screen"`、`mode="drive"`、`full_authority=True`、`confirmations=False`、`open.app`、`window.tile`、`drag.path` 与 `draw`；保留 `window_session.py` 严格单窗口/并行隔离不动。`portable.py` 新增 `desktop` 子命令入口并允许视觉会话以 `text_only=False` 启动 `ChatGPTProvider`；`session.py` 对 Windows 全桌面 Drive 客户端启用与 Mac 同款的批量 `penscript` 连画通道；`prompt.py`/`loop.py` 按能力动态开放 Windows `open` 与 `tile` 提示词；`pen.py` 新增 `画图`/`画图软件`/`paint`/`mspaint.exe` 别名识别。
- **共享 Rust 核（`clients/core`）**：新增 `TilePosition`、`Line::Tile`、`Line::Draw`、`parse_with_options` 与平滑连笔 `plan_stroke`；帧缓存上限 `16 → 128`；支持全屏 `client.state` 上报、动态能力协商、可选 `SessionCreate` 字段及 GUI `confirm`/`question`/`draw` 回调。
- **Windows 原生后端（`clients/windows`）**：新增 `desktop/tiling.rs`（六向分屏计算与负坐标副屏支持、安全应用与常用目录分类并修复 `powershell` 别名绕过 `safe_image`、叠加层坐标解析）、`win/desktop_ops.rs`（前台应用/光标位置/`open`/`tile`）及 STA 线程 `win/launch.rs::launch_direct`；`portable.rs` 放开 ChatGPT 订阅视觉（保留 DeepSeek 纯文本拦截）并新增 `SessionWorker::start_desktop`。
- **Windows 图形版（`skydiving.exe`）**：新增 `writer_full_desktop.rs` 复用 `clients/core::session::Client` + 全屏 `WGC` + `SendInput` + 全局 `Esc×2` / 鼠键接管急停；模式下拉框新增「AI · 全桌面接管（对标 Mac）」（第 4 项，无需预选窗口，启动自动折叠悬浮胶囊，确认与结束时自动展开），第 5 项保留单窗口内置大脑。

### v72 (English)

Windows full-desktop Mac-parity refactor, connecting the Windows GUI directly to the full shared `/v1/session` desktop engine while keeping the existing single-window private and lane isolation intact:
- **Shared Python brain**: added `DesktopSession` (`src/freefall/server/desktop_session.py`) inheriting directly from `Session` for `capture="screen"`, `mode="drive"`, `full_authority=True`, `confirmations=False`, `open.app`, `window.tile`, `drag.path`, and `draw` (leaving `window_session.py` untouched); added the `desktop` subcommand in `portable.py` and allowed vision sessions to launch `ChatGPTProvider(text_only=False)`; enabled Mac-parity batch `penscript` strokes for Windows Drive clients; gated Windows `open` and `tile` prompts on capabilities; added Windows Paint aliases to `CanvasPolicy`.
- **Shared Rust core (`clients/core`)**: added `TilePosition`, `Line::Tile`, `Line::Draw`, `parse_with_options`, and `plan_stroke`; raised frame retention `16 -> 128`; added full-screen `client.state` reporting, dynamic capability negotiation, optional `SessionCreate` fields, `TaskQuestion`/`TaskAnswer`, and GUI callbacks.
- **Windows backends (`clients/windows`)**: added `desktop/tiling.rs` (six-position tiling with negative monitor origins, safe app/folder classification blocking shell aliases including `powershell`, and overlay command parsing), `win/desktop_ops.rs`, and STA-thread `win/launch.rs::launch_direct`; allowed ChatGPT vision in `portable.rs` (keeping DeepSeek text-only) and added `SessionWorker::start_desktop`.
- **Windows GUI (`skydiving.exe`)**: added `writer_full_desktop.rs` running `clients/core::session::Client` with full-screen WGC, `SendInput`, and global double-Esc / user-takeover monitoring; added "AI · full desktop (Mac parity)" at `POLICY` index 4 (auto-folds while active, unfolds for confirmations and completion) while keeping the bundled single-window planner at index 5.

### v40–v71 · 2026-12-21

汇总本地 `v40–v71` 对 macOS、Windows 与共享大脑的升级与修复：
- **安全纯数学绘图与连笔提速**：新增受限 AST 沙盒 `penscript`（无 `exec/eval/compile`，带步数/循环/节点/边界硬预算）以及 `penellipse`、`penbezier` 平滑曲线原语；`LineParser` 在 `endscript` 校验通过后立即发笔，Mac 客户端对 `.stroke` 仅按窗口几何变化判定过期（不再因自身落墨、光标或工具栏刷新误杀 `stale_target`），`runDraw` 叠加层绘制记录自身区域以防止 `box` 后紧跟的 `click` 误判过期；同时压缩无边记（Freeform）开场找画笔提示词。
- **ChatGPT 订阅通道（`chatgpt:`）修复与提速**：`MAX_LINES_PER_CALL` 提至 `80`，`penscript ... endscript` 块内保留 Python 前导缩进；标记 `supports_turn_history = False` 消除每轮新建临时 Codex 线程时的历史膨胀，并收紧工具返回后的结束提示，保持 `requires_stream_completion = True`。
- **任务级低档思考与云端前缀缓存**：新增 `task_thinking = "auto"`（`auto`/`off`/`low`）按任务复杂度与阶段开启低档思考并支持 HTTP 400 单次降级重试；稳定 `system` 前缀并接入 `Anthropic` `cache_control: ephemeral`、`OpenAI Responses` `prompt_cache_key` 及缓存命中统计。
- **Mac 窗口分屏、语音预热与任务安全**：新增一等 `tile ["App"] left|right|top|bottom|max|center` 窗口分屏命令（Guide 与跨 `targetApp` 拒绝）；按住说话时提前预热按需截屏，并将非核对自动发送等待从 `1250 ms` 缩短至 `350 ms`（保留人工核对、中途改口与模糊联系人门禁）；补齐任务追问面板、画布身份守护、原文摘录与操作回执核验。
- **Windows（v40–v69 源码）**：完善云密钥记住偏好（`session_only`）、悬浮窗听写直达桌面路由、微软商店版画图启动与进程绑定、单实例保护及随包规划器打包检查。
- 保持原有默认任务预算不变（`60/60/60` 轮、`900 s`、`4096` token、连续 `10` 轮无进展上限），以及密码框、高风险确认、范围锁与连按两次 Esc 停止保护。

### v40–v71 (English)

Consolidated local `v40–v71` upgrades and fixes across macOS, Windows, and the shared Python brain:
- **Sandboxed math drawing and stroke reliability**: added a pure-AST `penscript` sandbox (no `exec`/`eval`/`compile`, with strict AST/step/loop/bounds budgets) plus `penellipse` and `penbezier` curve primitives; `LineParser` now emits validated `penscript` strokes immediately at `endscript`; the Mac client checks `.stroke` staleness against window geometry only (preventing self-ink, cursor, and toolbar dirty-rect `stale_target` cancellations) and records overlay ink from `runDraw`; tightened Freeform drawing-tool setup guidance.
- **ChatGPT plan provider (`chatgpt:`) fixes and speedups**: raised `MAX_LINES_PER_CALL` to `80`, preserved Python indentation inside `penscript ... endscript` blocks, added `supports_turn_history = False` to avoid bloating fresh ephemeral Codex threads, and tightened the post-tool completion instruction while keeping `requires_stream_completion = True`.
- **Task-adaptive low thinking and cloud prefix caching**: added `task_thinking = "auto"` (`auto`/`off`/`low`) with single-retry fallback on HTTP 400; stabilized the system prompt and added `Anthropic` `cache_control: ephemeral`, `OpenAI Responses` `prompt_cache_key`, and cache token timing fields.
- **macOS window tiling, faster dictation, and task safeguards**: added first-class `tile ["App"] left|right|top|bottom|max|center` (refused in Guide and across `targetApp`); pre-warmed on-demand capture during push-to-talk and lowered non-reviewed auto-send delay from `1250 ms` to `350 ms` (preserving review, correction, and ambiguous-contact gates); added task clarification panels, canvas identity checks, source-grounded excerpts, and action receipts.
- **Windows source (`v40–v69`)**: improved cloud key persistence preferences (`session_only`), floating dictation routing, Microsoft Store Paint launch/binding, single-instance protection, and bundled planner packaging checks.
- Preserved default task budgets (`60/60/60` turns, `900 s`, `4096` tokens, `10` failed turns in a row) along with password-field, risky-action, scope, and double-Esc protections.

### v39 · 2026-12-19

作者用 v38 实测：画图能画了，但画不完，停在“连续 6 轮失败”。
- 修好画图画不完：Mac 客户端会丢掉“画面已经变了”的命令，可它把自己刚画出的墨迹也当成了画面变化，于是每轮画完一两笔，下一笔就被跳过。现在自己画的笔画范围内的变化不算；范围外的变化（比如画布上弹出窗口）照样拦。
- 失败计数按开源项目的做法：只算一条都没成功的轮，有进展的轮不算。连续 10 个这样的轮才停（原来是任何一轮有失败就算，6 轮就停）。
- 普通任务默认最多 60 轮（原 40，画图和多步任务本来就是 60），每个任务最长 15 分钟（原 10 分钟）。

### v39 (English)

From the author's test of v38: drawings started but never finished, stopping after "6 turns in a row" of failures.
- Drawings finish: the Mac client drops commands written for a screen that has since changed, and it counted its own fresh ink as such a change, so after the first stroke or two of each turn the next one was skipped. Changes inside the strokes it drew no longer count; changes beyond them (a popover over the canvas) still do.
- Failures are counted like the open-source agents: only turns in which nothing worked count, and a turn with any progress resets the count. Ten such turns in a row stop the task (before: any turn with a failure counted, and six stopped it).
- Normal tasks get up to 60 turns by default (was 40; drawings and multi-step tasks already had 60), and up to 15 minutes (was 10).

### v38 · 2026-12-19

参照开源项目（Mars-CRM-Agent/OpenSkydive 等）放宽限制，能一次做完的不再拆成很多来回。
- 画图一次画完：模型一次想好整幅画，一回合最多画 40 笔，每笔最多 200 个点。Mac 上每一笔是一次真正的“按下、沿线拖动、松开”，不再一个点一个点地来回。去掉了每个点 1.5 秒的时限和逐点核对画面，这正是“绘制中断，已停止”的来源。一回合画完后看一次画布：没出现笔迹，就告诉模型“没有选中画笔，先选钢笔”，让它接着画。画图的确认也只问一次（“画图（同意后本次绘图的其余笔画不再询问）”），只管这一次任务、这一个 App 的笔画；开了全权模式就一次也不问。
- 上限放宽：普通任务最多 40 轮（原 16），画图和多步任务 60 轮（原 20），每个任务 10 分钟（原 3 分钟），模型每轮最多写 4096 个 token（原 600），连续 5 轮画面不变才停（原 3）。Windows 单窗口任务最多 40 步（原 16），重新规划最多 5 次（原 2），大脑的单窗口接口同步放宽（支持恢复的客户端最多 45 个动作回合，原 18）。
- 出错不停：接管模式下某一行被拒或失败，任务不再直接结束，原因会告诉模型，让它换个办法做。连续 6 轮都有失败才停。你点了“不”、你说了“只看/不要操作”、App 失去响应，仍然马上停。
- 一次写多条：模型每轮可写约 20 条命令（原最多 6 条），点输入框、打字、回车这类连续动作一轮写完。接管模式下“先……然后……”的多步请求不再先多调一次模型拆步骤，而是一个大脑从头做到尾，前后信息都在。后台模式仍会拆开，让各步可在不同窗口同时进行。
- 发消息：能认出“跟余潇说一声”“回复他”“告诉张三”“通知大家”“留言”这些说法。发完一条后还能接着做别的事，以前发完会锁住之后所有点击和输入。同一条消息不会重复发。
- “新建一个文档，然后写进去”：第二次“新建”不再被拒，只提醒复用同一个文档。
- 保持不变：不碰密码框；没让发的消息不发；连按两次 Esc 随时停止。

### v38 (English)

Limits loosened to match the open-source agents (Mars-CRM-Agent/OpenSkydive and others). Work that can be done in one go is no longer split into many round trips.
- Drawing in one go: the model plans the whole picture and draws up to 40 strokes a turn, each with up to 200 points. On the Mac each stroke is one real press, drag along the line and release, not a round trip per point. The per-point 1.5-second deadline and per-point screen check are gone; they caused "drawing interrupted, stopped". After a turn the canvas is checked once. If no ink appeared, the model is told the pen is not selected and carries on. Drawing asks once ("Draw (one yes covers this drawing)"), for this task and this app only, and never under full authority.
- Higher limits: 40 turns for a normal task (was 16), 60 for drawings and multi-step tasks (was 20), 10 minutes a task (was 3), 4096 tokens a reply (was 600), and a task stops after 5 unchanged turns (was 3). Windows single-window tasks: 40 steps (was 16) and 5 replans (was 2), and the brain's single-window endpoint follows (45 action turns for clients with recovery, was 18).
- Errors don't end the task: in Take over, a refused or failed line goes back to the model with the reason so it can try another way. Only 6 turns in a row with a failure stop the task. Your "no", an explicit "only look / don't touch" request and an app that stops answering still stop it at once.
- More per turn: about 20 commands a turn (was at most 6), so click a field, type and press Return go together. In Take over, "first… then…" requests no longer cost an extra model call to split them; one planner does the whole request with all of its context. Background mode still splits them so steps can run in separate windows at once.
- Messages: phrasings such as "跟余潇说一声", "回复他", "告诉张三", "通知大家" and "留言" are recognised as sends. After a send other work can go on; before, every later click and keystroke was locked. The same message is never sent twice.
- "Create a document, then write into it": a second "new" is no longer refused; the model is reminded to reuse the same document.
- Unchanged: password fields are never touched, messages you did not ask for are never sent, and pressing Esc twice still stops at any time.

### v37 · 2026-12-19

按作者实测反馈，去掉三处多余的确认，Mac 和 Windows 都改了。
- 语音识别完直接执行：终稿显示约 1.25 秒后自动发出，期间可按 Esc 或“编辑”。想每次先确认，可在设置里打开“发送前核对语音”。发给相似名称的联系人、中途改口时，仍会先请你核对。
- 搜索交给 Agent 直接在浏览器里做，不再弹出“公开检索”面板。面板只在点放大镜或“公开检索…”时打开。
- 后台和接管模式下，新建 Word、新建 TXT、备忘录插图直接完成；要模型起草的正文生成后直接写入。演练模式仍只预览。给别人发消息仍要“确认并发送”，开了全权模式就直接发。
- 修好第 32 版的误锁：“用百度搜索某大学官网”里的“官网”是要搜的对象，不再被当成“只能在官网里搜”，任务不会一步都不执行就结束。真正的“在官网里搜”，现在可以先打开浏览器、输入官网地址、点链接进去。
- 新增“全权模式”（默认关闭，在设置的“操作确认”里打开，开启时要先确认一次风险）。开启后执行任务不再弹任何确认：发送、删除、付款、按坐标点击、跨窗口传值、并行任务的每一步、发消息都直接执行，Windows 开始任务前的说明也不再弹。仍然不碰密码框，不执行危险的系统命令，连按两次 Esc 随时停止。Mac 上按坐标点击也不再被客户端单独拦下。
- “在哪里搜”只作提示，不再拦操作。之前句子里同时有“搜”和“官网 / 那个页面”，就只许在网站自带的搜索框里打字，猜错时任务一步不走就结束。现在模型仍被提醒优先用网站自己的搜索框，但换别的办法也能做完；代价是说“在官网里搜某人”时，它偶尔可能还是去用百度。
- 发送把关只管真的发消息：“如果、等我、先写、预览、定时”这类词单独出现时，不再把一句话当成“写消息先别发”；在浏览器地址栏、搜索引擎页面里按回车，永远不算发消息。微信、QQ、网页聊天和“发送”按钮的保护不变。
- 作者 12-18 成功和 12-19 失败的 9 句原话做成了固定测试：每句都要在真实的大脑规则下走完“打开浏览器、百度搜索、点进官网”。
- 安装说明：README 增加 Windows 的“复制给你的 Agent”安装提示词和手动安装步骤；新增 [Windows 安装与自检](docs/AGENT_START_WINDOWS.md) 和一键构建自检脚本 `clients/windows/scripts/verify_setup.ps1`。GitHub 自动测试在 Windows 上跑这个脚本，并把构建好的 `skydiving.exe` 保留 30 天，登录 GitHub 即可下载试用（未签名）。

### v37 (English)

Three extra approval steps removed after the author's own testing, on Mac and Windows.
- Dictation runs at once: the final text shows for about 1.25 seconds, then it is sent. Esc or Edit stops it. Turn on Review dictation before sending to confirm every time. Similar contact names and mid-task corrections still ask first.
- Searches are done by the agent in your browser. The public-search panel opens only from the magnifier or Public search….
- In Background and Take over, a new Word document, text file or note is made directly, and drafted text is written as soon as it is ready. Rehearse still only previews. Messages to people still need Confirm and send, unless full authority is on.
- Fixed a v32 over-lock: in "search Baidu for a university's official site" the site is what to find, not where to search, so the task no longer ends before its first step. A real in-site search may now open the browser, enter the site's own address and follow links.
- New Full authority setting (off by default, under Safety; turning it on asks you to accept the risk once). While on, tasks never stop to ask: sends, deletions, payments, pointer clicks, transfers between windows, each parallel-task step and messages run at once, and Windows no longer shows its task-start notice. Password fields and dangerous system commands are still off limits. Press Esc twice to stop. The Mac client no longer refuses pointer clicks on its own under full authority.
- Where to search is advice, not a lock. A request that said both "search" and "official site" or "that page" used to allow typing only into the site's own search field, and a wrong guess ended the task before its first step. The model is still told to prefer the site's own search field, but another way can finish the task. The cost: "search the official site for someone" may sometimes still go through Baidu.
- The delivery check covers real sends only. "If", "wait for me", "write first", "preview" or "scheduled" alone no longer turn a request into holding back a message, and Return in the browser's address bar or on a search engine's page is never a send. Chat apps, web chats and Send buttons keep their protection.
- The author's nine sentences, the one that worked on 12-18 and the eight that failed on 12-19, are now fixed tests: each must run open the browser, search Baidu, click into the official site under the real brain rules.
- Setup: the READMEs gain a copy-to-your-agent prompt and manual steps for Windows, with a new [Windows setup guide](docs/AGENT_START_WINDOWS.md) and a one-step build and self-check script, `clients/windows/scripts/verify_setup.ps1`. GitHub's automatic checks run it on Windows and keep the built `skydiving.exe` for 30 days for signed-in users to download (unsigned).

### v25–v36 · 2026-12-19

- v25：Mac 和 Windows 说话时都能实时看到本机识别的字幕，松开后先核对终稿，可以取消。
- v26：发送、删除这类受保护的操作，每次都要单独批准，批准只能用一次。接管模式下按指针位置点击、拖动，也要先确认。不再往密码框里自动输入。
- v27–v29：Windows 的窗口任务接入私有会话，执行的就是核对过的那一步操作。加入经用户同意的本机中英文离线识字。启动应用前核对它的身份，启动批准只对这一次请求有效。
- v30–v31：互不相关的 2–3 个任务，可以分别在各自的窗口里并行做，每个任务一个颜色的光标，两端都支持。会抢键盘鼠标的任务不会同时执行。
- v32：执行时一直遵守你说的范围限制。没有新证据就不报“完成”，避免假成功。减少不必要的多轮规划。
- v33：可以在指定网站内搜索，也可以一次搜多个主题，结果按顺序汇入一份草稿。目前只支持公开的静态网页，要先核对来源。
- v34：第一步操作开始前，可以改口一次。Windows 增加控件指引。
- v35：能听懂“找一下”“分别搜”这类口语，也能识别否定和列举；会区分“在本页查找”和“在整个网站搜索”。两端共用同一份 61 条对照表。
- v36：在 Mac 上原生编译并跑完全部测试，修好 6 项只有 Mac 才会出现的失败。
  - “先……同时……再把两者写进 Word”这类有先后顺序的指令，不会被拆成并行任务。
  - 没有具体搜索内容的“查”字，不会抢走并行任务。
  - 测试按更严的规则更新：指针点击要先确认，不往密码框输入，没有证据不能报完成。

### v25–v36 (English)

- v25: Live on-device captions while you speak on Mac and Windows, with a final review before sending and a way to cancel.
- v26: Protected actions such as sending or deleting need a one-time approval each time. In Take over, clicking or dragging at the pointer asks first. Password fields are never typed into.
- v27–v29: Windows window tasks run in private sessions bound to the reviewed operation. Optional offline Chinese and English text recognition, only with consent. Apps are identified before launch, and a launch approval covers one request.
- v30–v31: Two or three independent tasks can run side by side in their own windows, each with its own cursor colour, on both platforms. Tasks that need the keyboard and mouse never run at once.
- v32: Your limits on scope are kept through execution. Success needs fresh evidence, so a task no longer reports done without it. Fewer unnecessary planning rounds.
- v33: Search inside a named site or several topics at once, and collect the results in order into one draft. Public static pages only, after you check the source.
- v34: Correct a request once before its first action. Windows adds guidance on controls.
- v35: Understands spoken search cues, negation and lists, and tells "find on this page" from "search the site". Both platforms share the same 61 test cases.
- v36: First native Mac build and full test run of v25–v35, fixing six failures that only a Mac could catch.
  - Ordered requests ("first …, meanwhile …, then put both in Word") are no longer split into parallel tasks.
  - A search word without search terms no longer takes over parallel tasks.
  - Tests now follow the stricter rules: clicks at the pointer ask first, password fields are never typed into, and "done" needs evidence.

- 共享大脑与双端安全可靠性全面升级：普通任务默认上限提升至 16 轮（复合与原生绘画自动 20 轮、180 秒；Windows 单窗口同步放宽至 16 步），并新增连续无画面变化停滞保护与 `_needs_settle` 非执行轮次零空等；补齐中文 macOS 常见系统应用别名映射；新增可核验语义路径复用（`freefall paths`，剥离隐私参数与未脱敏人名/正文，支持与「清空记忆」联动清理且异常隔离不拖垮主任务）；MCP `freefall_act` 增加可选本机核验参数（`wait_change`/`expect_text`，防止操作前已存在文字误判成功）。
- Mac 客户端新增默认开启的任务期按需屏幕采集（恢复采集保持单调帧序号并等待首帧新图）、确认三点上下文绑定（弹窗→批准→执行任一阶段目标切换即以 `confirm_stale` 拒绝）、系统内置离线 Vision OCR 兜底（限定目标应用可见窗口并排除密码框）及通义千问/豆包预设。
- Windows 客户端新增统一显式免确认策略（跨窗口传值、视觉点拖及简繁体/驼峰高风险按钮永不豁免，且修复确认拒绝线程竞态）、任务期 WGC 16×16 亮度指纹变化检测与重试防旧图、自主应用路由、目标绑定视觉手势接管、有限多步失败恢复以及 OpenAI/通义千问/豆包预设。
- Shared brain and cross-platform reliability upgrades: raised default task budgets to 16 turns (20 for compound/drawing tasks, 180 s; Windows single-window raised to 16 steps), added visual stall protection and `_needs_settle` skip on non-mutating turns, expanded Chinese macOS/Windows app aliases, added verified semantic shortcut learning (`freefall paths`, privacy-filtered, synced with memory clear, error-isolated), and added optional local change/text verification to MCP `freefall_act`.
- macOS client adds default-on task-scoped on-demand screen capture (with monotonic frame sequences and post-resume fresh-frame gating), 3-point confirmation context binding (`confirm_stale`), offline Vision OCR scoped to target app windows while excluding password fields, and Qwen/Doubao presets.
- Windows client adds unified opt-in auto-confirm (never bypassing cross-window transfers, pointer clicks/drags, or Simplified/Traditional/camelCase high-risk buttons, with race-free denial handling), task-scoped WGC 16×16 luminance change detection with live-fingerprint retry verification, app routing, target-bound visual gestures, bounded pre-commit failure recovery, and OpenAI/Qwen/Doubao presets.

- Mac 和带内置服务的 Windows 可从软件发起 ChatGPT 登录，浏览器授权后使用订阅中的 Codex 额度。Windows 新增读取选定窗口、跨步骤引用和经核对的跨窗口填写。
- Start ChatGPT sign-in in the Mac app or the Windows build with its bundled runtime. Authorize in your browser to use Codex plan access. Windows adds window text extraction, result reuse and reviewed transfers between windows.

- Windows 可在本机启动随程序构建的单窗口规划器。独立的分析步骤可并行，依赖结果先合并，实际修改逐步核对。新增慢窗口回读与延迟按钮练习，状态不明时不重发操作。
- Windows can run the shared window planner over private pipes. Independent analysis can overlap. The client checks delayed updates without repeating the action. See the [Windows build instructions](clients/windows/README.md) for the optional runtime and practice task.

- [Windows 11 x64 源码预览](clients/windows/README.md)加入悬浮窗、可选普通话语音、写作和新建 TXT、DOCX。先在练习窗口试填字、勾选和点击。AI 任务默认不附图，逐轮按选定窗口声明候选操作。完整语音需另配本地模型。
- The Windows source preview adds a floating window, optional local Mandarin dictation, document writing and single-window tasks. The local planning service supports both window protocol versions. Windows checks build the client and test hidden controls independently of the Mac job.

### macOS · Mac 客户端

- 新建 Word 文档或纯文本文件时，可以指定原文或让模型起草。起草后可修改并核对，确认写入时会校验文件，遇到同名文件不会覆盖。当前空白 Word 文档仍需核对窗口。
- 普通桌面任务中按住说话键插话，或在执行中输入下一条指令，会请求停止旧任务。可以先核对已执行的部分，在悬浮窗编辑后提交剩余操作。实时语音会话不走此流程。
- 多步骤调度优先推进后面有依赖的分析分支，仍限制最多三个并发步骤。日志按步骤记录规划、读屏、推理、执行和等待画面所用的毫秒数。

- 接管模式下，独立绘画任务默认最多 10 轮，保留手动设置的上限。模型报告尚未画完时，会核对最近一次收笔和画面变化，条件满足才尝试补画。真正的提问、切换应用或没有新笔迹时暂停。真实绘画效果仍待复测。

- 修复接管绘制中断时把鼠标键当作键盘按键处理的异常。连续笔画会核对画面变化，若绘制中途被拒绝会停止并尝试松开鼠标。历史记录可区分部分失败原因，旧记录仍能读取。

- 多步骤请求可引用前面的结果，最多并行执行三个独立步骤。操作桌面时按顺序使用键鼠。前一步失败、取消或结果缺失会阻止后续提交。
- 消息草稿可核对听写原话、切换联系人或群聊、从本机名称纠正近音词。仅在客户端提供可核对控件时尝试提交。要求发送时默认核对一次，已主动开启免确认时仍需明确指令。仅起草的请求不会发送。重名、原草稿非空或结果未核实时停止。部分 Mac 微信窗口不提供搜索控件，此时无法自动找人。
- 其他应用和多步骤任务保留完整指令，交给桌面模型处理。通用流程对能识别的发送动作核对前一步的正文，确认时显示拟发送内容。
- 接管模式可用前台鼠标在目标应用的画布上尝试绘制笔画。临时屏幕标记不计作应用内绘制。
- 新建 DOCX 会核对文件和正文。向现有空白 Word 文档写入前先核对窗口，内容或目标变化须重新确认。备忘录仍可选择插入静态 PNG。写入结果不明时保留提示并阻止原请求重复提交。
- 支持双方协商的按键听写回传。新客户端可先核对本地草稿，旧客户端沿用原有行为。听写超时后可在悬浮窗重试。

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
