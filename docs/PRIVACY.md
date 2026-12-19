# 隐私与操作边界 · Privacy and control

[中文](../README.zh-CN.md) · [English](../README.md)

## 公开检索与单份草稿 · Public search and one draft

普通的搜索请求由 Agent 在你的浏览器里直接操作，搜索引擎会像你亲自搜索一样收到关键词。检索面板只在你点放大镜或“公开检索…”时打开。检索面板会先在本机列出关键词和来源。确认后，所选公开网站或搜索引擎会收到关键词、网络地址和常规连接信息，可能留存或转交。站内检索先请求公开页，再检查是否有唯一、同源的只读搜索表单。域名解析依赖本机网络设置，网页请求直接连接核对后的公网 IPv4 地址，不使用浏览器代理、登录、Cookie 或模型。Mac 使用系统 `/usr/bin/curl`，请求网址只经进程私有管道传递，Windows 使用 WinHTTP。依赖代理才能访问的网络请勿使用。请勿填写私人、保密或敏感内容。

用户可以选择从浏览器窗口读取公开地址。切换到内置检索须先核对来源，指定原浏览器或登录状态时需明确同意更换方式。不跟随重定向、结果链接或页面脚本。网络请求停止后，已发出的查询无法撤回。静态标题和摘要可能不完整或有误。核对草稿并单独批准才生成新文件，导出的文本可能包含关键词、网页摘录和来源网址。

Ordinary search requests are carried out by the agent in your browser, so the search engine receives the terms as if you searched yourself. The panel opens only from the magnifier or Public search…. The panel proposes a local plan first. Once approved, each selected site or engine receives the terms, IP address and connection metadata and may retain or forward them. Site search first checks a public page for one same-origin GET search form. The system resolves the host. Requests connect directly to a checked public IPv4 address without browser proxy settings, credentials, cookies or model calls. On Mac the system curl receives the URL over a private pipe. Windows uses WinHTTP. Avoid this mode on proxy-only networks and never enter sensitive data.

Importing a public address from a selected browser window is optional. Review the source and explicitly accept switching away from a named browser or signed-in view. Search does not follow redirects or result links or run page scripts. Stopping cannot retract a sent request. Static excerpts can be incomplete or misleading. Check the draft before separately approving a new file. It may contain terms, excerpts and source URLs.

## Windows 11 x64 · 源码预览

[Windows 客户端](../clients/windows/README.md)的本地指令和可选普通话转写在本机运行。说话中的临时字幕只在本机绘制，字幕窗会请求系统排除采集，设置失败时不显示。松手后终稿仅填入输入框，不会执行。AI 写作请求发送写作要求。确认 AI 窗口任务后，所选模型会收到指令、目标应用名、可见控件名称和位置、候选操作和本次步骤记录。内置窗口会话默认只使用控件，不发送输入框的值。显式选择附图还会发送目标窗口图像。发现密码控件或无法判断时阻止发送图像。应用有时无法正确标记敏感区域，使用前请先关闭私密内容。名称、记录和图片可能暴露私人信息。云端模型可能收费。偏好保存在 `%LOCALAPPDATA%\Skydiving\writer.json`，选择记住的密钥保存在 Windows 凭据管理器。停止无法撤销已提交的操作。

在本地指令模式明确批准「本机识字」只会识别所选窗口的文字，不连接模型。内置 AI 任务若同意附图，且可见控件少于 3 个，系统也可能在本机识别图中文字并把文字随图片一并发给所选模型。识别文字只能用作参考，本次任务之后的动作均需逐步核对。预览可主动清除。

明确要求打开未运行的应用时，Windows 客户端可在本机查询应用注册路径及用户和公共开始菜单中的匹配快捷方式。查找结果只用于本次定位和确认，不建立安装清单，不把查得的路径附加到模型请求。启动前请核对完整路径。第三方程序的离线签名验证不检查在线吊销状态，无法保证程序及其插件的行为。每次启动均需单独批准。

Local commands and optional Mandarin dictation run on the PC. Previews stay local. The caption panel stays hidden if Windows cannot set its capture exclusion. Final text only fills the request field. AI writing shares the prompt. Approved AI window tasks share the request, target application name, visible control labels and bounds, eligible actions and task history with the chosen provider. Bundled window sessions omit field values. Images require separate consent. Detected password fields or an unverifiable control tree block images. Applications may mislabel sensitive areas. Close private content first. These inputs can contain sensitive information and incur charges. Preferences stay under LocalAppData. Saved keys use Windows Credential Manager. Stopping cannot undo submitted actions.

In Local mode, approving `local ocr` reads one window on the device without a model. In a bundled AI task, opting into window images also lets the app share locally recognized text with the chosen model when fewer than three controls are visible. OCR output is evidence only. Sharing it requires review of all subsequent actions in that task. Clear the local preview when finished.

An explicit request to open a closed application can trigger local App Paths and Start menu lookups. The client does not keep an inventory or append discovered paths to model requests. Verify the full path before approving each launch. Offline signature checks for third-party apps do not check online revocation or guarantee the behavior of an app or its plug-ins.

并行窗口使用独立的内置会话。每路只向所选模型提供该路指令、应用名、可见控件名称与位置及步骤记录。多路可能同时计费。窗口标题、本地进程及窗口标识用于选窗与复核。分路不启用附图、识字、录音、剪贴板、跨窗口传值或实体输入。每步操作都要单独核对。执行期间仅检查 Esc 和前台窗口以便紧急停止，不记录其他按键。

Parallel windows use separate bundled sessions. The provider receives each task's request, app name, visible control names and locations, and step history separately. Multiple requests can incur simultaneous charges. Titles and process/window identifiers are used for local selection and checks. Images, OCR, audio, clipboard, transfers and physical input are disabled for these tasks. Review each action. The temporary emergency monitor checks only Esc and foreground ownership during execution.

## macOS · 什么会离开电脑？

- 连接后，应用默认仅在任务或实时会话期间按需采集屏幕（可在「设置 → 隐私」关闭按需模式恢复常开采集），空闲约 2 秒后自动暂停。按所选范围和模型，屏幕图像、窗口信息与辅助功能文字会交给本机服务处理，部分可能随请求发给模型提供方。当目标应用无障碍控件过少时，Mac 端可使用系统内置离线 Vision OCR 识别目标应用可见窗口内的文字，并自动屏蔽密码框区域。优先选择单个应用，先关掉敏感内容。
- 本机普通话的临时字幕不进入任务、历史或模型。默认终稿显示 1.25 秒后提交，可用 Esc 撤销。打开“发送前核对语音”后，需点确认才提交。相似名称和中途改口仍需核对。若允许共享本应用，字幕显示期间会阻止相关画面送出。其他软件或外接相机仍可能看到屏幕。
- 麦克风用于语音。普通话本机听写或本地 Whisper 可在本机转写，文字仍可能发给云模型。云端听写会发送音频，云端朗读会发送回复文字。实时模式可能持续传输声音和画面。安全检查和模型路由也可能涉及其他服务，请阅读共享说明中的接收方。
- “常用人名和群名”保存在这台 Mac 的应用设置里，可随时清空。应用用它提示本机普通话识别并在本地推荐近似名称。专用流程不扫描通讯录。选定的名称会用于微信或 QQ 搜索，正文会写入对应应用，相关内容仍可能出现在共享画面中。
- Word 和文本编辑专用写作流程会把本次写作要求交给所选模型，可能产生用量。这个请求不附加屏幕图像、历史或记忆。直接指定正文时不调用写作模型。正常会话的屏幕共享设置仍然有效，草稿也可能出现在画面里。生成的正文需要核对后才能写入。新文件保存在下方的 Drafts 目录。
- 普通任务执行时用按键说话插入新指令，应用会请求停止旧任务。请检查外部应用的实际状态，只提交剩余操作。已产生的效果无法由停止操作撤销。
- 对多步骤请求，所选模型可能多次收到原始指令和所依赖的上一步结果。读取屏幕时还会收到画面。同一画面的独立分析可以并行，可能增加模型用量。确认框可以显示将发送的正文，请留意旁人和屏幕共享。
- 记忆可将部分近期任务和偏好加入后续请求；开启记忆时，本机可记录脱敏后的语义操作路径（`~/.skydiving/verified-paths.json`，0600 权限，不存坐标、正文、密码或人名），可通过「清空记忆」或 `freefall paths clear` 一键删除。应用备注可能在相关应用处于前台或作为操作对象时发送。用本机模型时，也要单独检查语音、朗读、实时和安全检查的配置。
- 演练会阻止实际执行。选择云模型演练时仍可能发出请求。想离线检查，请用[隔离自检](AGENT_START.md)。连按两次 Esc 停止操作，退出应用可结束当前共享。另行启动的服务由启动者管理。
- 减少低风险询问只适用于普通输入框。识别到的高风险操作、跨步骤传值和按坐标点击或拖动仍需确认。打开“全权模式”后不再询问任何操作，包括发送消息，看错或点错会直接生效；密码框和危险系统命令仍不碰。密码框不接受自动操作。识别到的名字和窗口可能有误。微信和 QQ 的专用流程要求单独确认对象和正文。起草请求只填草稿。通用接管对其他界面的识别取决于应用提供的信息和模型判断。结果不明时，先检查目标应用。

## What may be shared?

A running session defaults to task-scoped on-demand screen capture (pausing automatically while idle; configurable in Settings → Privacy). During tasks or Live sessions, screen images, window details and accessible UI text are processed by the local service and may be sent to your chosen provider. When an app exposes too few accessibility elements, macOS uses offline system Vision OCR scoped to the target app's visible windows while excluding password fields. Limit capture to one app when possible and close sensitive windows before connecting.

Tentative Mandarin captions stay out of tasks, history and model requests. By default the final text is submitted after a 1.25-second preview. Esc cancels. Turning on Review dictation before sending requires Confirm. Similar names and mid-task corrections still require review. When sharing this app, frames are withheld while the caption is visible. Other recording tools or cameras may still see it.

Local speech recognition can keep audio on the Mac while sending transcripts to your selected model. Cloud transcription receives audio. Cloud speech output receives reply text. Live mode may continuously stream audio and screen content. Routing and safety checks can involve additional providers. Review the recipients shown in the disclosure.

Names and groups are saved in the app’s settings on this Mac. Clear the field to remove them. The app uses the list for local Mandarin recognition and name suggestions. It does not import your contacts. The selected name is used in WeChat or QQ search. Drafts and search results can appear on a shared screen.

For recognized Word and TextEdit drafting requests, the writing model receives the current writing instruction without added screenshots, history or memory. Literal document text skips generation. The normal session can still share the screen, including visible drafts. Review the proposed body before writing. New files go in the Drafts subfolder below.

Interrupting a regular task with push-to-talk requests a stop. Check what happened in other apps and submit only the remaining work. Stopping cannot undo prior actions.

Multi-step tasks can send the original request and prerequisite outputs to your selected model several times. Reading a view also shares an image. Concurrent analyses may process the same view separately and increase usage. The confirmation can display message content on screen.

Enabled memory, verified semantic shortcuts (`~/.skydiving/verified-paths.json`, owner-only, storing abstract control names without coordinates, bodies, passwords, or recipients; cleared via Clear memory or `freefall paths clear`), and per-app notes may add context to prompts. Check all service choices even when the main model is local. Rehearsal suppresses actions but may still contact a selected cloud model. Use the [isolated self-test](AGENT_START.md) for an offline check.

Press Esc twice to stop actions. Quit the app to end sharing. A separately started service has its own lifecycle. Reducing optional prompts applies only to ordinary named fields. Detected high-risk actions, transfers between steps and pointer clicks or drags still require approval. With Full authority on, nothing asks, sending messages included, and mistakes take effect at once; password fields and dangerous system commands stay off limits. Secure inputs are blocked. Supervise execution. The WeChat and QQ shortcuts require a separate recipient and message review. Draft requests only fill a draft. General controls depend on the app and model. Check the destination before retrying.

## Mac 并行任务 · Parallel tasks on Mac

开始前核对分配页上的应用、窗口和服务地址。每条任务独立发送任务文字、应用名称和该窗口的可访问控件信息（包括名称、标识、帮助、位置和尺寸）。这些文字可能含私人信息。所选模型可能按每路分别计费。窗口标题仅在本机用于选窗与核对。连接还向服务传递临时编号、颜色、组标识和进程窗口标识。原始窗口与组标识不转给模型。每路禁用图像、录音、记忆、应用笔记、MCP 和实体输入。任何操作前关闭敏感窗口。

任务互不共享审批或结果。用户须核对每次按下或填入。应用按钮可能触发外部操作。已递交的系统调用无法撤销。填写后只能核对字符数，遇到不确定结果请人工核对，切勿重复提交。

Check the applications, windows and service address before starting. Each connection shares the task, app name and accessible control metadata such as labels, identifiers, help, location and size. Labels can be private. Each model request can incur charges. The selected window title stays local to selection and review. The service also receives an ephemeral slot, color, group and process/window identity. Group and window keys stay out of model prompts. Each lane disables images, audio, memory, app notes, MCP and physical input. Close sensitive windows first.

Approvals and results stay separate. Review every press and fill. A button can have external effects. Stopping cannot undo a submitted OS call. Fills can only check the character count. Verify uncertain outcomes before trying again.

## 本机位置 · Local storage

| 位置 / Location | 用途 / Contents |
| --- | --- |
| macOS Keychain | 在应用中保存的 API 密钥 / Keys saved in the app |
| `~/Library/Application Support/Skydiving/` | 服务路径、任务历史及 Drafts 内的 DOCX 和 TXT / Service pointer, history, DOCX and TXT in Drafts |
| `~/Library/Logs/Skydiving/brain.log` | 本机服务诊断 / Local service diagnostics |
| `~/.skydiving/` | 记忆、应用备注、模型、任务和本地控制通道 / Memory, app notes, models, tasks and control channel |
| `~/.config/skydiving/config.toml` | 可选本机配置 / Optional service configuration |
| macOS UserDefaults | 语言、快捷键、模式、听写提示与确认偏好 / Language, shortcuts, modes, vocabulary and confirmations |

旧版数据不会自动迁入。日志、历史和草稿可能含私人内容。反馈问题时请重现场景，只分享脱敏后的最小示例。不要上传整个配置目录、收件人、聊天记录、录音或原始截屏。

Legacy data directories are not automatically imported. History, logs and drafts may contain private content. Share only a minimal redacted reproduction. Keep local configuration, recipients, messages, audio and screen captures private.

## ChatGPT 订阅 · ChatGPT plan

由用户在软件中发起，首次可能从 [OpenAI 的 GitHub 发布页](https://github.com/openai/codex/releases/tag/rust-v0.175.0) 下载官方组件，解包前核验 SHA-256。Mac 优先复用已登录的可信 Codex。新登录在系统浏览器完成，凭据由官方组件管理。单独的组件与账号目录位于 Mac 的 ~/Library/Application Support/Skydiving/ChatGPT 或 Windows 的 %LOCALAPPDATA%/Skydiving/ChatGPT。关闭订阅选项或停止服务后登录仍可能保留。请勿公开该目录。指令、写作内容及授权的窗口信息或图片会发往 OpenAI，可消耗订阅的 Codex 额度。

Sign-in starts in the app. On request, the app downloads a pinned Codex release from OpenAI's GitHub repository and checks its SHA-256 before extraction. A Mac can reuse an existing trusted ChatGPT sign-in. For a new sign-in, the browser and Codex handle credentials. The component and separate profile live in the folders listed above. Stopping the service or selecting another provider can leave the account signed in. Keep that directory private. Requests, writing content and shared window information or images can reach OpenAI and consume Codex allowance.

Windows 读取的片段在本机临时保留。选段转写作会追加到正文。确认 AI 整理会把所选内容发给所配模型。跨窗口填入的文字由目标应用处理，可能触发自动提交。
Windows keeps extracted snippets temporarily in memory. Copying to the writer appends to the document. Approving AI summarization sends the selected text to your provider. The destination application may submit text as soon as it is filled.

## 改口与只指引 · Corrections and guidance

单窗口任务在首次操作前可以协商一次改口。旧指令可能已经发给模型。确认改口后，原指令、改口文字与重新核对的窗口信息可能再次发给所选模型并计费。Mac 沿用该应用窗口原有的共享范围。Windows 的改口仅限无附图的控件核对，按住说话使用本机识别。只输入完成后愿意与所选模型分享的内容。停止无法撤回已发出的请求，也不能撤销已发生的操作。重新填写仍需单独批准。

A single-window task may offer one correction before its first action. The original request may have reached the model already. Confirming can send the original instruction, your edit and refreshed window information to the selected provider and incur further charges. Mac retains the selected app's sharing scope. Windows corrections use control-only review and local speech transcription. Stopping cannot recall previous requests or undo actions. Any revised input needs separate approval.

Windows 只指引可在所选控件附近显示标注。标注不会点击或填写，也不会扩大原来的共享范围。附近的人仍可能看见屏幕上的文字。目标变动时请重新核对窗口。

Windows guidance can display annotations near selected controls. Annotations do not click, type or expand the sharing scope. People nearby may see the displayed text. Recheck the window after any change.
