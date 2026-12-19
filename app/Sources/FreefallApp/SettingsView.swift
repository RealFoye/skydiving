import FreefallClient
import FreefallCore
import SwiftUI

/// The app's seven settings categories. Identifiers stay stable across language changes.
struct SettingsView: View {
    enum Pane: String, CaseIterable, Identifiable {
        case general, models, permissions, voice, privacy, shortcuts, about
        var id: String { rawValue }
        var title: String {
            switch self {
            case .general: return tr("通用", "General")
            case .models: return tr("模型", "Model")
            case .permissions: return tr("权限", "Permissions")
            case .voice: return tr("说话与朗读", "Voice")
            case .privacy: return tr("隐私与确认", "Privacy & confirmation")
            case .shortcuts: return tr("快捷键", "Shortcuts")
            case .about: return tr("关于", "About")
            }
        }
    }

    @ObservedObject private var language = LanguageStore.shared
    @StateObject private var grants = PermissionsModel()
    @Environment(\.onboardingStatic) private var isStatic
    @ObservedObject var state: AppState
    @ViewState var pane: Pane = .general
    @StateObject var mic = MicrophonePermission()
    @StateObject var appNotes = AppNotesModel()
    @ViewState var noteApp = ""
    @ViewState var noteText = ""
    /// The app whose notes Remove is about to delete (asks first).
    @ViewState var removeNotesApp: String?

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(Pane.allCases.enumerated()), id: \.element) { index, item in
                    Button { pane = item } label: {
                        HStack(spacing: 12) {
                            Text(String(format: "%02d", index + 1)).font(OB.mono(11))
                                .foregroundStyle(item == pane ? OB.accentText : OB.ink2).accessibilityHidden(true)
                            Text(item.title).font(.system(size: 13.5, weight: item == pane ? .bold : .medium))
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 12).frame(height: 38)
                        .background(item == pane ? OB.surface : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityAddTraits(item == pane ? .isSelected : [])
                }
                Spacer()
                HStack { OBChute(size: 18); Text("Skydiving").font(OB.mono(12)) }
                    .padding(12).foregroundStyle(OB.ink2)
            }
            .padding(.horizontal, 12).padding(.top, 44).padding(.bottom, 12)
            .frame(width: 216).background(OB.card)
            Rectangle().fill(OB.line).frame(width: 1)
            VStack(alignment: .leading, spacing: 16) {
                Text(pane.title).font(OB.serif(30)).padding(.horizontal, 34).accessibilityAddTraits(.isHeader)
                if isStatic {
                    content.fixedSize(horizontal: false, vertical: true).frame(height: 460, alignment: .top).clipped()
                } else {
                    ScrollView { content }.id(pane)
                }
            }
            .padding(.top, 34)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .foregroundStyle(OB.ink)
        .toggleStyle(CanopySwitch())
        .tint(OB.accentText)
        .frame(width: 860, height: 560)
        .background(OB.surface)
        .ignoresSafeArea()
        .environment(\.locale, Locale(identifier: language.drawn == "zh" ? "zh-Hans" : "en"))
        .id(language.drawn)
    }

    var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch pane {
            case .general: general
            case .models: models
            case .permissions: permissions
            case .privacy: privacy
            case .shortcuts: shortcuts
            case .voice: voice
            case .about: about
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 34).padding(.bottom, 24)
        .formStyle(.columns)
        .font(.system(size: 13.5))
        .labeledContentStyle(PaperLabelStyle())
    }

    @ViewState private var askAutomatic = false
    var confirmationChoice: some View {
        Toggle(isOn: Binding(get: { !state.confirmRisky }, set: { on in
            if on { askAutomatic = true } else { state.setAutomaticActions(false) }
        })) {
            VStack(alignment: .leading, spacing: 4) {
                Text(tr("减少低风险询问", "Fewer low-risk prompts")).font(.headline)
                Text(state.confirmRisky
                     ? (state.canChangeConfirmation
                        ? tr("默认关闭。仅减少普通输入框的询问。发送、删除、付款和按坐标操作仍需确认。", "Off by default. Reduce prompts in ordinary fields. Sending, deleting, paying and pointer actions still require approval.")
                        : tr("请先结束当前任务或录音。", "Finish the current task or recording first."))
                     : tr("已开启。高风险操作、跨窗口传值和按坐标操作仍需确认。", "On. High-risk actions, transfers between windows and pointer actions still require approval."))
                    .font(T.callout).foregroundStyle(state.confirmRisky ? OB.ink2 : P.cutaway).fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(state.confirmRisky && !state.canChangeConfirmation)
        .alert(tr("减少低风险询问？", "Reduce low-risk prompts?"), isPresented: $askAutomatic) {
            Button(tr("取消", "Cancel"), role: .cancel) {}
            Button(tr("了解风险，开启", "Accept risk and enable"), role: .destructive) {
                state.setAutomaticActions(true, acknowledged: true)
            }
        } message: {
            Text(tr("识别或选错输入框会填入错误内容。此设置会保留到你主动关闭。风险确认、目标核对与紧急停止始终有效。", "Mistakes can put text in the wrong field. This stays on until you turn it off. Protected actions still require approval. Target checks and emergency stop stay on."))
        }
    }

    @ViewState private var askFullAuthority = false
    var fullAuthorityChoice: some View {
        Toggle(isOn: Binding(get: { state.fullAuthority }, set: { on in
            if on { askFullAuthority = true } else { state.setFullAuthority(false) }
        })) {
            VStack(alignment: .leading, spacing: 4) {
                Text(tr("全权模式", "Full authority")).font(.headline)
                Text(state.fullAuthority
                     ? tr("已开启。执行任务时不再询问，发送、删除、付款和按坐标操作都会直接执行。密码框和危险系统命令仍不碰，连按两次 Esc 随时停止。",
                          "On. Tasks never ask: sending, deleting, paying and pointer actions run at once. Password fields and dangerous system commands stay off limits. Press Esc twice to stop.")
                     : (state.canChangeConfirmation
                        ? tr("默认关闭。开启后执行任务时不再弹出任何确认。", "Off by default. When on, tasks never stop to ask.")
                        : tr("请先结束当前任务或录音。", "Finish the current task or recording first.")))
                    .font(T.callout).foregroundStyle(state.fullAuthority ? P.cutaway : OB.ink2).fixedSize(horizontal: false, vertical: true)
            }
        }
        .disabled(!state.fullAuthority && !state.canChangeConfirmation)
        .alert(tr("开启全权模式？", "Turn on full authority?"), isPresented: $askFullAuthority) {
            Button(tr("取消", "Cancel"), role: .cancel) {}
            Button(tr("了解风险，开启", "Accept risk and enable"), role: .destructive) {
                state.setFullAuthority(true, acknowledged: true)
            }
        } message: {
            Text(tr("开启后，Skydiving 执行任务时不再询问你，包括发送消息、删除、付款、按坐标点击和跨窗口传值，看错或点错都会直接生效。密码框和危险系统命令仍然不碰。此设置会保留到你主动关闭，连按两次 Esc 随时停止。",
                    "Skydiving will no longer ask before any action, including sending messages, deleting, paying, pointer clicks and transfers between windows. Mistakes take effect at once. Password fields and dangerous system commands stay off limits. This stays on until you turn it off. Press Esc twice to stop at any time."))
        }
    }

    var general: some View {
        VStack(alignment: .leading, spacing: 18) {
            PaperGroup(tr("界面", "Interface")) {
                LabeledContent {
                    OBLanguagePicker()
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tr("界面语言", "Language")).font(.headline)
                        Text(tr("立即切换。系统弹窗下次启动时更新。", "Changes now. System prompts update on relaunch."))
                            .font(T.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Toggle(tr("显示桌面悬浮窗", "Show floating bar"), isOn: $state.showFloatingBar)
                loginRow
            }
            PaperGroup(tr("工作", "Work")) {
                LabeledContent(tr("默认工作方式", "Default mode")) {
                    ModeSegments(mode: $state.mode, driveAllowed: state.driveConsent).frame(width: 328)
                }
                confirmationChoice
                fullAuthorityChoice
            }
            PaperGroup(tr("初次设置", "Setup")) {
                LabeledContent(tr("新手引导", "Onboarding")) {
                    Button(tr("重新运行引导", "Run onboarding again")) { state.runOnboarding() }
                        .buttonStyle(OBSecondaryButton())
                        .accessibilityHint(tr("重新打开引导，已保存的设置和授权不变。", "Restarts setup and keeps your settings and consent."))
                }
            }
            if !isStatic { behavior }
        }
    }

    @ViewBuilder var behavior: some View {
            PaperGroup(tr("操作习惯", "Behaviour")) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(tr("速度", "Speed"))
                        Spacer()
                        Text(tr("稳妥", "Careful")).font(T.caption).foregroundStyle(P.ink3)
                        Slider(value: $state.speed, in: 0...1, step: 0.5).frame(width: 150)
                        Text(tr("快速", "Fast")).font(T.caption).foregroundStyle(P.ink3)
                    }
                    Text(tr("稳妥模式会在每步操作后等待画面稳定。", "Careful waits for the screen to settle after every step.")).font(T.callout).foregroundStyle(P.ink2)
                }
                Toggle(tr("并行任务中显示带编号的彩色光标", "Show numbered, colour-coded cursors for parallel tasks"), isOn: $state.showLaneCursors)
                    .disabled(!state.showBuddy)
                Toggle(tr("操作或指引时显示助手光标", "Show the assistant cursor for actions and guidance"), isOn: $state.showBuddy)
                Text(tr("空闲、听写和思考时隐藏，任务结束后自动收起。", "Hidden while idle, listening or thinking. Disappears when the task ends."))
                    .font(T.callout).foregroundStyle(P.ink2)
            }
            PaperGroup(tr("屏幕标注", "Drawing on screen")) {
                Toggle(isOn: $state.drawingOn) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tr("允许 Skydiving 在屏幕上标注", "Let Skydiving draw on my screen"))
                        Text(tr("显示方框、箭头、步骤编号、笔记和文字回复。按 Esc 全部清除，点按可单独关闭。", "Boxes, arrows, numbered steps, notes and written answers. Esc clears them; click one to dismiss it."))
                            .font(T.callout).foregroundStyle(P.ink2)
                    }
                }
                Toggle(isOn: $state.drawingsVisible) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tr("允许模型看到自己的标注", "Let the model see its drawings"))
                        Text(tr("将标注放进截屏，供模型核对位置。私密模式始终隐藏标注。", "On: the drawings are in the screenshots, so the model can check where it drew. Private mode never includes them."))
                            .font(T.callout).foregroundStyle(P.ink2)
                    }
                }
                Picker(tr("光标速度", "Pointer speed"), selection: $state.cursorSpeed) {
                    Text(tr("慢", "Slow")).tag(Theme.Buddy.Speed.slow)
                    Text(tr("正常", "Normal")).tag(Theme.Buddy.Speed.normal)
                    Text(tr("快速", "Fast")).tag(Theme.Buddy.Speed.fast)
                }
                .pickerStyle(.segmented)
            }
            startupSection
    }

    var safetySection: some View {
        PaperGroup(tr("操作确认", "Safety")) {
            confirmationChoice
            fullAuthorityChoice
            if isStatic {
                LabeledContent(tr("确认时限", "Countdown")) {
                    Text(tr("\(state.countdown) 秒", "\(state.countdown) s")).font(T.mono.monospacedDigit())
                }
            } else {
            Stepper(value: $state.countdown, in: 1...10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack { Text(tr("确认时限", "Countdown")); Spacer(); Text(tr("\(state.countdown) 秒", "\(state.countdown) s")).font(T.mono.monospacedDigit()).foregroundStyle(P.ink2) }
                    Text(tr("超过时限仍未确认，Skydiving 会取消这次操作。", "Without approval, the action is cancelled when time runs out.")).font(T.callout).foregroundStyle(P.ink2)
                }
            }
            .disabled(!state.confirmRisky || state.fullAuthority)
            }
            Toggle(isOn: $state.driveConsent) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("允许接管", "Allow Take over"))
                    Text(tr("接管模式使用你的鼠标和键盘。连按两次 Esc 停止。", "Take over uses your real mouse and keyboard. Press Esc twice to stop.")).font(T.callout).foregroundStyle(P.ink2)
                }
            }
            LabeledContent(tr("停止", "Stop")) { Text(tr("连按两次 Esc，始终有效", "Esc twice, always on")).foregroundStyle(P.ink2) }
            VStack(alignment: .leading, spacing: 4) {
                if isStatic {
                    LabeledContent(tr("鼠标接管灵敏度", "Pointer tolerance")) { Text(state.pointerTolerance.title) }
                } else {
                Picker(tr("鼠标接管灵敏度", "Pointer tolerance"), selection: $state.pointerTolerance) {
                    ForEach(PointerTolerance.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                }
                Text(state.pointerTolerance.note + tr("适用于接管和演练模式。", " Used in Take over and Rehearse.")).font(T.callout).foregroundStyle(P.ink2)
            }
        }
    }

    var brainSection: some View {
        PaperGroup(tr("模型服务", "Brain")) {
            LabeledContent(tr("模型服务", "Brain")) {
                HStack(spacing: 8) {
                    statusDot
                    TextField("", text: $state.brainURL).font(T.mono).textFieldStyle(.roundedBorder).frame(width: 230)
                    if case .unreachable = state.status { Button(tr("重试", "Retry")) { state.connect() } }
                }
            }
            if let note = state.brainNote {
                Text(note).font(T.callout).foregroundStyle(P.ink2).textSelection(.enabled)
            }
            Toggle(isOn: $state.autoStartBrain) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("自动启动模型服务", "Start the brain automatically"))
                    Text(tr("本机地址没有服务响应时，Skydiving 会用你选择的模型和密钥启动服务。", "When nothing answers at a local brain URL, Skydiving starts one with your model and keys."))
                        .font(T.callout).foregroundStyle(P.ink2)
                }
            }
            LabeledContent(tr("服务商与模型", "Provider and model")) {
                HStack {
                    Picker("", selection: Binding(get: { state.provider }, set: { name in
                        state.provider = name
                        state.model = BrainLaunch.provider(named: name).defaultModel
                        state.brainSettingsChanged()
                    })) {
                        ForEach(BrainLaunch.providers, id: \.name) { Text($0.displayName).tag($0.name) }
                    }.labelsHidden().frame(width: 110)
                    TextField("", text: $state.model).font(T.mono).textFieldStyle(.roundedBorder).frame(width: 130)
                        .onSubmit { state.brainSettingsChanged() }
                }
            }
            ChatGPTPlanRow(state: state)
        }
    }

    var statusDot: some View {
        let (text, color): (String, Color) = {
            switch state.status {
            case .connected: return (tr("已连接", "Connected"), P.landed)
            case .connecting: return (tr("连接中", "Connecting"), P.hold)
            case .unreachable: return (tr("连接失败", "Not reachable"), P.cutaway)
            case .off: return (tr("未连接", "Not connected"), P.ink3)
            }
        }()
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(T.caption).foregroundStyle(P.ink2)
        }
    }

    @ViewState var keyDraft = KeychainDraft()
    @ViewState var keyAccount = "OPENAI_API_KEY"

    var models: some View {
        VStack(alignment: .leading, spacing: 20) {
            brainSection
            PaperGroup(tr("API 密钥", "API keys")) {
                Picker(tr("密钥", "Key"), selection: $keyAccount) {
                    ForEach(BrainLaunch.keyAccounts, id: \.self) { Text($0).font(T.mono) }
                }
                .onChange(of: keyAccount) { _, _ in
                    keyDraft = KeychainDraft()
                }
                if state.keyIsSaved(keyAccount) && !keyDraft.replacing {
                    LabeledContent(tr("已保存在钥匙串中", "Saved in Keychain")) {
                        Button(tr("替换", "Replace")) { keyDraft.beginReplacement() }
                    }
                } else {
                    HStack {
                        SecureField(tr("粘贴密钥", "Paste the key"), text: $keyDraft.value)
                        Button(tr("保存", "Save")) {
                            if keyDraft.save(using: { KeychainStore.save($0, account: keyAccount) }) {
                                state.keySaved(account: keyAccount)
                            }
                        }.disabled(!keyDraft.canSave)
                    }
                }
                if keyDraft.saveFailed { Text(tr("未能存入钥匙串，请重试。", "Could not save to Keychain. Try again.")).foregroundStyle(.red) }
                Text(tr("密钥保存在登录钥匙串。Skydiving 只通过进程环境变量把所选模型的密钥和语音所用的 OpenAI 密钥交给它启动的本机服务，不写入文件或日志。保存密钥或更换模型会重启该服务。自行启动或远程运行的服务使用自己的环境配置。", "Keys stay in your login Keychain. Skydiving hands the selected model's key (and the OpenAI key, for voice) only to the brain it starts on this Mac, as that process's environment: never over the network, never to files or logs. Saving a key or changing the model restarts that brain. A brain you start yourself, or a remote one, uses its own environment."))
                    .font(T.callout).foregroundStyle(P.ink2)
            }
        }
    }

    var privacy: some View {
        VStack(alignment: .leading, spacing: 20) {
            safetySection
            if !isStatic {
            PaperGroup(tr("数据共享", "What leaves your Mac")) {
                Picker(tr("共享范围", "Share"), selection: $state.captureMode) {
                    Text(tr("整个屏幕", "Whole screen")).tag(CaptureMode.screen)
                    Text(tr("私密模式 · 单个应用", "Private mode: one app")).tag(CaptureMode.app)
                }
                if state.captureMode == .app {
                    Picker(tr("共享的应用", "App to share"), selection: $state.privateApp) {
                        Text(tr("选择应用", "Pick an app")).tag("")
                        ForEach(Self.appChoices(state.privateApp), id: \.self) { Text($0).tag($0) }
                    }
                }
                Toggle(isOn: $state.captureOnDemand) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tr("仅在任务或实时会话期间采集屏幕", "Capture screen only during tasks or Live"))
                        Text(tr("默认开启。空闲时暂停屏幕采集，开始任务或实时会话时自动恢复。", "On by default. Pauses capture while idle and resumes automatically when a task or Live starts."))
                            .font(T.callout).foregroundStyle(P.ink2)
                    }
                }
                Text(state.sendingText + tr("。", ".")).font(T.callout).foregroundStyle(P.ink2)
                Text(state.captureMode == .screen
                     ? tr("共享当前显示器上所有窗口的画面。语音和应用文字的处理方式见上方说明。", "Every window on the display you are using streams to the model while Skydiving runs, plus your voice and the text of the app you are using.")
                     : tr("只发送所选应用的窗口，其他区域会被遮住。读取和操作仅限该应用。", "Only that app's windows are sent; everything else is blacked out, and Skydiving reads and acts in that app only."))
                    .font(T.callout).foregroundStyle(P.ink2)
                if state.companion.memoryEnabled {
                    Text(state.shownRecipients.isEmpty ? Disclosure.memoryLocal : Disclosure.memorySent)
                        .font(T.callout).foregroundStyle(P.ink2)
                }
                if appNotes.answer.enabled, !appNotes.answer.apps.isEmpty {
                    Text(Disclosure.appNotesLine(recipient: state.notesRecipient))
                        .font(T.callout).foregroundStyle(P.ink2)
                }
            }
            PaperGroup(tr("模型可见内容", "What the model sees")) {
                Toggle(tr("允许模型看到 Skydiving", "Let the model see Skydiving"), isOn: $state.letModelSeeFreefall)
                Text(tr("关闭后，截屏会隐藏助手光标、提示和输入框。", "Off: the buddy, pills and popover are hidden from screen capture.")).font(T.callout).foregroundStyle(P.ink2)
            }
            memorySection
            appNotesSection
            }
        }
    }

    var permissions: some View {
        VStack {
            PaperGroup(tr("系统权限", "Permissions")) {
                permissionRow(tr("屏幕录制", "Screen Recording"), grants.screen) {
                    PermissionsModel.open("Privacy_ScreenCapture")
                }
                permissionRow(tr("辅助功能", "Accessibility"), grants.accessibility) {
                    PermissionsModel.open("Privacy_Accessibility")
                }
                permissionRow(tr("麦克风", "Microphone"), mic.status == .authorized,
                              button: mic.status == .notDetermined ? tr("允许", "Allow") : tr("打开设置", "Open")) {
                    Task { await mic.resolve { PermissionsModel.open("Privacy_Microphone") } }
                }
                .disabled(mic.requesting)
                .onAppear { grants.poll(); mic.refresh() }
                .onDisappear { grants.stopPolling() }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    grants.refresh(); mic.refresh()
                }
            }
        }
    }

    /// Running apps for the Private mode picker, keeping the saved one listed.
    static func appChoices(_ saved: String) -> [String] {
        var apps = AppState.shareableApps()
        if !saved.isEmpty, !apps.contains(saved) { apps.insert(saved, at: 0) }
        return apps
    }

    func permissionRow(_ name: String, _ ok: Bool, button: String = tr("打开设置", "Open"), action: @escaping () -> Void) -> some View {
        LabeledContent(name) {
            HStack {
                Image(systemName: ok ? "checkmark.circle.fill" : "circle").foregroundStyle(ok ? P.landed : P.ink3)
                Button(button, action: action)
            }
        }
    }

    var shortcuts: some View {
        VStack(alignment: .leading, spacing: 20) {
            PaperGroup(tr("快捷键", "Keys")) {
                LabeledContent(tr("按住说话", "Push to talk (hold)")) {
                    ShortcutRecorder(state: state, current: state.companion.talk, others: [state.companion.stop, state.companion.open],
                                     clearable: false) { s in
                        if let s { state.companion.talk = s }
                    }
                }
                LabeledContent(tr("打开输入框", "Open the command box")) {
                    ShortcutRecorder(state: state, current: state.companion.open, others: [state.companion.talk, state.companion.stop],
                                     clearable: true) { s in
                        state.companion.open = s
                    }
                }
                if let note = state.openShortcutNote { Text(note).font(T.callout).foregroundStyle(P.cutaway) }
                LabeledContent(tr("停止所有操作", "Stop everything")) { Keycap(text: "Esc Esc") }
                LabeledContent(tr("备用停止键", "Also stop with")) {
                    ShortcutRecorder(state: state, current: state.companion.stop, others: [state.companion.talk, state.companion.open],
                                     clearable: true) { s in
                        state.companion.stop = s
                    }
                }
                LabeledContent(tr("确认 / 取消", "Confirm / cancel")) { HStack { Keycap(text: "Return"); Keycap(text: "Esc") } }
                if let note = state.shortcutNote { Text(note).font(T.callout).foregroundStyle(P.cutaway) }
                Text(tr("连按两次 Esc 始终停止所有操作，不能修改。已由系统用于聚焦搜索、截屏或切换应用的快捷键不可用。", "Esc twice always stops everything and cannot be changed. Shortcuts macOS already uses (Spotlight, screenshots, app switching and others) are refused."))
                    .font(T.callout).foregroundStyle(P.ink2)

            }
        }
    }

    @ViewState var microphoneList: [AudioInputDevice] = []

    var voice: some View {
        VStack(alignment: .leading, spacing: 20) {
            PaperGroup(tr("语音输入", "Dictation")) {
                MandarinChoice(state: state)
                Toggle(tr("发送前核对语音", "Review dictation before sending"), isOn: $state.reviewSpeech)
                    .disabled(state.listening || state.transcribing)
                Text(tr("默认关闭：终稿显示 1.25 秒后直接提交，可按 Esc 取消。打开后需点确认才提交。发现相似名称或中途改口时总会请你核对。",
                        "Off by default: the final text is submitted 1.25 seconds after recognition. Esc cancels. When on, choose Confirm to submit. Similar names and corrections always ask."))
                    .font(T.callout).foregroundStyle(P.ink2)
                Group {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(tr("常用人名和群名", "Names and groups")).font(.headline)
                        TextField(tr("输入准确的微信备注或群名，用逗号分隔", "Exact contact and group names, separated by commas"), text: $state.speechVocabulary)
                            .textFieldStyle(.roundedBorder)
                        Text(tr("最多 80 个，只存在本机。例如「联系人：小林，群聊：周末骑行群」。为本机普通话提供提示，相似名称由你选。", "Up to 80 local hints, e.g. 联系人：小林，群聊：周末骑行群. You choose between similar names.")).font(T.callout).foregroundStyle(P.ink2)
                    }
                }
            }
            PaperGroup(tr("声音", "Voice")) {
                Picker(tr("麦克风", "Microphone"), selection: Binding(get: { state.companion.microphoneUID ?? "" },
                                                        set: { state.companion.microphoneUID = $0.isEmpty ? nil : $0 })) {
                    Text(tr("系统默认", "System default")).tag("")
                    ForEach(microphoneList) { Text($0.name).tag($0.uid) }
                    if let uid = state.companion.microphoneUID, MicrophoneChoice.resolve(uid: uid, in: microphoneList) == nil {
                        Text(tr("未连接，使用系统默认", "Not connected (system default)")).tag(uid)
                    }
                }
                LabeledContent(tr("音频格式", "Format")) { Text(tr("24 kHz 单声道，每段 40 毫秒", "24 kHz mono, 40 ms chunks")).font(T.mono).foregroundStyle(P.ink2) }
                Text(tr("按住说话键时开启麦克风，实时模式下持续开启。拔出所选设备后自动使用系统默认麦克风。", "The microphone opens while you hold the talk keys, and stays open while Live is on. A chosen microphone that is unplugged falls back to the system default."))
                    .font(T.callout).foregroundStyle(P.ink2)
            }
            if !state.macMandarin {
                PaperGroup(tr("语音转文字", "Speech to text")) {
                    Toggle(isOn: Binding(get: { state.voiceLocal }, set: { on in state.setVoiceLocal(on) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tr("在本机识别语音", "Voice stays on this Mac"))
                            Text(tr("由本机 Whisper 服务（\(BrainLaunch.Voice.localURL)）转写语音，只有转写后的文字发送给所选模型。启用时实时模式关闭。首次使用请按 README 配置服务。", "Your speech is turned into text by a Whisper server on this Mac (\(BrainLaunch.Voice.localURL)), never sent to a cloud service. The text of your request still goes to the model you picked. Live mode stays off while this is on, because it streams your voice to its model. Set up the server once: the README section Voice that stays on your Mac."))
                                .font(T.callout).foregroundStyle(P.ink2)
                        }
                    }
                    Picker(tr("说话语言", "Language"), selection: Binding(get: { state.voiceLanguage }, set: { code in
                        state.voiceLanguage = code
                        state.brainSettingsChanged()
                    })) {
                        ForEach(BrainLaunch.Voice.languages, id: \.code) { Text(Lang.isChinese ? (Locale(identifier: "zh-Hans").localizedString(forLanguageCode: $0.code) ?? tr("自动", "Auto")) : $0.name).tag($0.code) }
                    }
                    Text(tr("帮助语音识别和模型理解你的请求，仅适用于 Skydiving 启动的服务。", "The language you speak. It goes to speech to text and tells the model how to read your request. Applies to the brain Skydiving starts."))
                        .font(T.callout).foregroundStyle(P.ink2)
                }
                SpeechRecognitionSection(state: state)
            }
            PaperGroup(tr("朗读回复", "Spoken replies")) {
                Toggle(isOn: $state.voiceOn) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tr("朗读回复", "Speak replies"))
                        Text(tr("默认关闭。开启后也会读出屏幕上的文字回复。", "Off by default. Answers are always written on screen; this reads them out loud too."))
                            .font(T.callout).foregroundStyle(P.ink2)
                    }
                }
                Picker(tr("朗读引擎", "Voice engine"), selection: $state.voiceEngine) {
                    Text(tr("本机", "On this Mac")).tag(SpeechSettings.Engine.system)
                    Text(tr("OpenAI 云端", "OpenAI (cloud)")).tag(SpeechSettings.Engine.openai)
                }
                .disabled(!state.voiceOn)
                .onChange(of: state.voiceEngine) { _, _ in state.voiceName = "" }
                Picker(tr("声音", "Voice"), selection: $state.voiceName) {
                    Text(tr("默认", "Default")).tag("")
                    if state.voiceEngine == .system {
                        ForEach(SystemSpeech.voices, id: \.id) { v in Text(v.name).tag(v.id) }
                    } else {
                        ForEach(SpeechSettings.cloudVoices, id: \.self) { Text($0.capitalized).tag($0) }
                    }
                }
                .disabled(!state.voiceOn)
                HStack {
                    Text(tr("语速", "Rate"))
                    Spacer()
                    Text(tr("慢", "Slow")).font(T.caption).foregroundStyle(P.ink3)
                    Slider(value: $state.voiceRate, in: 0...1).frame(width: 150)
                    Text(tr("快速", "Fast")).font(T.caption).foregroundStyle(P.ink3)
                }
                .disabled(!state.voiceOn)
                LabeledContent(tr("试听", "Test")) {
                    Button(tr("试听回复", "Play a test reply")) { state.playTestReply() }
                        .accessibilityHint(tr("用选定的声音朗读一句示例，无需麦克风。", "Speaks one sample line in the chosen voice. No microphone needed."))
                }
                .disabled(!state.voiceOn)
                Text(state.voiceEngine == .system
                     ? tr("使用本机朗读，无需密钥或外发文字。按说话键或 Esc 停止。", "Spoken on this Mac: no key, nothing leaves your computer. The talk keys or Esc stop it at once.")
                     : (state.keyIsSaved("OPENAI_API_KEY")
                        ? tr("每条回复的文字会发给 OpenAI，边接收边播放。按说话键或 Esc 停止。", "Each reply's text goes to OpenAI with your OpenAI key and plays as it streams. The talk keys or Esc stop it at once.")
                        : tr("请在“模型”中设置 OpenAI 密钥。未配置时使用本机朗读。", "Needs an OpenAI key (Settings > Models). Until then replies are spoken on this Mac.")))
                    .font(T.callout).foregroundStyle(P.ink2)
            }
        }
        .onAppear { microphoneList = state.microphones.inputDevices() }
    }

    @ViewState var launchAtLogin = false
    @ViewState var launchNote: String?

    var loginRow: some View {
            OBSwitch(title: tr("登录时打开 Skydiving", "Open Skydiving at login"), isOn: Binding(get: { launchAtLogin }, set: { on in
                state.loginItem.set(on)
                launchAtLogin = state.loginItem.isOn
                launchNote = state.loginItem.note
            }), hint: tr("登录时自动启动", "Start automatically at login"))
            .onAppear {
                launchAtLogin = state.loginItem.isOn
                launchNote = state.loginItem.note
            }
            .help(launchNote ?? "")
    }

    var startupSection: some View {
        PaperGroup(tr("版本更新", "Updates")) {
            Text(tr("Alpha 版从源码安装。更新时请按新版安装说明重新构建。", "This alpha is built from source. Follow the installation guide to rebuild a newer version."))
                .font(T.callout).foregroundStyle(P.ink2)
        }
    }

    @ViewState var memoryContents = MemoryStore.Contents()

    var memorySection: some View {
        PaperGroup(tr("记忆", "Memory")) {
            Toggle(isOn: $state.companion.memoryEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(tr("记住我最近的任务和偏好", "Remember my recent tasks and preferences"))
                    Text(tr("记录保存在本机。请求时会把简短摘要发给所选模型。", "Stored locally. A short summary is shared with your selected model when you make a request."))
                        .font(T.callout).foregroundStyle(P.ink2)
                }
            }
            if memoryContents.isEmpty {
                Text(tr("还没有记忆。", "Nothing remembered yet.")).font(T.callout).foregroundStyle(P.ink3)
            } else {
                ForEach(memoryContents.preferences) { e in
                    LabeledContent(tr("偏好", "Preference")) { Text(e.text).font(T.callout).lineLimit(2).textSelection(.enabled) }
                }
                ForEach(memoryContents.tasks) { e in
                    LabeledContent(tr("任务", "Task")) { Text(e.text).font(T.callout).lineLimit(1).truncationMode(.middle).textSelection(.enabled) }
                }
            }
            Button(tr("清空记忆", "Clear memory")) {
                state.clearMemory()
                memoryContents = state.memory.load()
            }
            .disabled(memoryContents.isEmpty)
        }
        .onAppear { memoryContents = state.memory.load() }
    }

    /// Per-app notes (#143): the brain keeps them and sends an app's notes
    /// only while that app is the one Freefall works in or the one in front.
    var appNotesSection: some View {
        PaperGroup(tr("应用专属备注", "Notes for one app")) {
            Text(tr("例如在邮件应用中使用特定签名。只有在操作该应用或它位于前台时，才会附上相应备注。备注无法关闭风险确认。", "Instructions the model follows in one app only, such as how to sign emails in your mail app. An app's notes are sent only with requests while that app is the one Skydiving works in or the one in front, never for other apps. They never turn confirmations off."))
                .font(T.callout).foregroundStyle(P.ink2)
            Text(Disclosure.appNotesLine(recipient: state.notesRecipient)).font(T.callout).foregroundStyle(P.ink2)
            if !appNotes.answer.enabled {
                Text(tr("服务配置已关闭备注（app_notes = false），不会发送。", "Notes are off in the brain's config (app_notes = false), so none are sent."))
                    .font(T.callout).foregroundStyle(P.ink3)
            }
            ForEach(appNotes.answer.appNames, id: \.self) { app in
                LabeledContent(app) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            // Keyed by position, never by the text: two equal notes
                            // would make SwiftUI log a fault that quotes them.
                            ForEach(Array((appNotes.answer.apps[app] ?? []).enumerated()), id: \.offset) { _, line in
                                Text(line).font(T.callout).lineLimit(2).textSelection(.enabled)
                            }
                        }
                        Button(tr("移除", "Remove")) { removeNotesApp = app }
                            .disabled(appNotes.working)
                    }
                }
            }
            Picker(tr("应用", "App"), selection: $noteApp) {
                Text(tr("选择正在运行的应用", "Choose a running app")).tag("")
                ForEach(appNotes.choices, id: \.self) { Text($0).tag($0) }
            }
            TextField(tr("备注", "Note"), text: $noteText, prompt: Text(tr("单行，最多 200 个字符", "One line, up to 200 characters")))
            Button(tr("添加备注", "Add note")) {
                appNotes.add(app: noteApp, note: noteText) { ok in if ok { noteText = "" } }
            }
            .disabled(appNotes.working || noteApp.isEmpty || noteText.trimmingCharacters(in: .whitespaces).isEmpty)
            if let why = appNotes.error { Text(why).font(T.callout).foregroundStyle(.red) }
        }
        .confirmationDialog(
            tr("移除 \(removeNotesApp ?? "此应用") 的全部备注？", "Remove all notes for \(removeNotesApp ?? "this app")?"),
            isPresented: Binding(get: { removeNotesApp != nil }, set: { if !$0 { removeNotesApp = nil } }),
            titleVisibility: .visible
        ) {
            Button(tr("移除全部备注", "Remove all notes"), role: .destructive) {
                if let app = removeNotesApp { appNotes.remove(app: app) }
                removeNotesApp = nil
            }
            Button(tr("取消", "Cancel"), role: .cancel) { removeNotesApp = nil }
        } message: {
            Text(tr("该应用的所有备注都将删除，操作无法撤销。", "Every note for this app is deleted. This cannot be undone."))
        }
        .onAppear {
            appNotes.refreshChoices()
            appNotes.refresh()
        }
    }

    var about: some View {
        VStack(alignment: .leading, spacing: 20) {
            Section {
                HStack(spacing: 12) {
                    Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 40, height: 40)
                    VStack(alignment: .leading) {
                        Text("Skydiving").font(T.title)
                        Text(tr("RealFoye 维护 · 基于 Freefall 二次开发 · MIT", "Maintained by RealFoye · Built on Freefall · MIT"))
                            .font(T.callout).foregroundStyle(P.ink2)
                        if let url = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md") {
                            Button(tr("第三方许可", "Third-party notices")) { NSWorkspace.shared.open(url) }.buttonStyle(LinkButton())
                        }
                        Text(tr("版本 \(Freefall.version)，开源，支持多种模型。", "Version \(Freefall.version). Open source, model-agnostic.")).font(T.callout).foregroundStyle(P.ink2)
                    }
                }
            }
        }
    }
}

private struct PaperLabelStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.label
            Spacer(minLength: 0)
            configuration.content
        }
    }
}

/// Native controls and bindings stay inside each row. The enclosing stack
/// supplies separators without using a second, nested scrolling form.
struct PaperGroup<Content: View>: View {
    let title: String
    let content: Content
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title.uppercased()).font(OB.mono(11.5, .semibold)).tracking(1).foregroundStyle(OB.ink2)
                .padding(.bottom, 9).accessibilityAddTraits(.isHeader)
            OBRule(strong: true)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 13)
                .overlay(alignment: .bottom) { OBRule() }
        }
    }
}

extension BrainLaunch.Provider {
    var displayName: String {
        switch name {
        case "Demo": return tr("演示模型", "Demo")
        case "Local": return tr("本机模型", "Local")
        case "Qwen": return tr("通义千问", "Qwen")
        case "Doubao": return tr("豆包", "Doubao")
        case ChatGPTPlan.providerName: return tr("ChatGPT 订阅", "ChatGPT plan")
        default: return name
        }
    }
}
