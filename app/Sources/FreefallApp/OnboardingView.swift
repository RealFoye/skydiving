import AppKit
import FreefallClient
import FreefallCore
import SwiftUI

/// First run: seven screens, one idea each (FreefallCore `OnboardingFlow`
/// holds the order and the gates). 860 x 590, hidden title bar.
///
/// Gates kept from before: nothing is captured or sent before the disclosure
/// is accepted for everyone who would receive data (`AppState.connect()`
/// still refuses on its own), Skip never passes the disclosure or the
/// permissions page, and the only step that can send (a dry run on your own
/// screen) needs the consent at that moment.
struct OnboardingView: View {
    @ObservedObject var state: AppState
    @StateObject var perms = PermissionsModel()
    @StateObject var mic = MicrophonePermission()
    @ViewState var flow: OnboardingFlow
    @ViewState var keyDraft = KeychainDraft()
    @ViewState var apps: [String] = []
    @ViewState var guide: GuidePhase
    @ViewState var guideTask: Task<Void, Never>?
    @ViewState var launchAtLogin = false
    @ViewState var launchNote: String?
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @ObservedObject private var language = LanguageStore.shared
    @Environment(\.onboardingStatic) var isStatic
    @ScaledMetric(relativeTo: .largeTitle) var titleSize: CGFloat = 34
    @ScaledMetric(relativeTo: .title3) var subtitleSize: CGFloat = 14.5
    /// Screenshots only: Accessibility, Screen Recording, Microphone as shown.
    var previewGrants: [Bool]?
    var finish: () -> Void

    static let size = CGSize(width: 860, height: 590)

    init(state: AppState, flow: OnboardingFlow = OnboardingFlow(), guide: GuidePhase = .idle,
         previewGrants: [Bool]? = nil, finish: @escaping () -> Void = {}) {
        self.state = state
        _flow = State(initialValue: flow)
        _guide = State(initialValue: guide)
        self.previewGrants = previewGrants
        self.finish = finish
    }

    var facts: OnboardingFlow.Facts { OnboardingFlow.Facts(consentCovered: state.disclosureAccepted) }

    var body: some View {
        HStack(spacing: 0) {
            altimeter
            Rectangle().fill(OB.line).frame(width: 1).accessibilityHidden(true)
            VStack(spacing: 0) {
                scrolling {
                    VStack(alignment: .leading, spacing: 0) {
                        header
                        stepBody.padding(.top, flow.step == .firstTry ? 4 : 16)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 44)
                    .padding(.bottom, 4)
                }
                .id(flow.step)
                .transition(pageTransition)
                .clipped()
                footer.padding(.horizontal, 44).padding(.top, 10)
            }
            .padding(.top, 34).padding(.bottom, 24)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(OB.surface)
        .environment(\.locale, Locale(identifier: language.drawn == "zh" ? "zh-Hans" : "en"))
        .id(language.drawn)
        .ignoresSafeArea()
        .onAppear {
            perms.poll()
            mic.refresh()
            apps = SettingsView.appChoices(state.privateApp)
            launchAtLogin = state.loginItem.isOn
            launchNote = state.loginItem.note
        }
        .onDisappear {
            perms.stopPolling()
            guideTask?.cancel()
            state.testVoice?.stop()
        }
        // Back from System Settings: pick up a switch turned on there.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            mic.refresh()
            perms.refresh()
        }
    }

    var pageTransition: AnyTransition {
        reduceMotion ? .opacity
            : .asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity),
                          removal: .move(edge: .leading).combined(with: .opacity))
    }

    var pageAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.5, dampingFraction: 0.88)
    }

    // MARK: - Moves

    func move(_ change: (inout OnboardingFlow) -> Bool) {
        var f = flow
        guard change(&f) else { return }
        if f.finished { complete(); return }
        withAnimation(pageAnimation) { flow = f }
    }

    func primary() {
        switch flow.step {
        case .share:
            state.acceptDisclosure()
            move { $0.next(facts) }
        default:
            move { $0.next(facts) }
        }
    }

    func complete() {
        guideTask?.cancel()
        state.testVoice?.stop()
        state.onboarded = true
        finish()
    }

    var primaryTitle: String {
        switch flow.step {
        case .welcome: return tr("开始设置", "Get started")
        case .share: return tr("我已了解并同意", "I understand")
        case .firstTry: return tr("完成", "Done")
        case .permissions: return tr("继续下降", "Keep descending")
        default: return tr("继续", "Continue")
        }
    }

    var primaryEnabled: Bool {
        switch flow.step {
        case .share: return !(state.captureMode == .app && state.sharedApp == nil)
        case .firstTry: return flow.canFinish(facts)
        default: return true
        }
    }

    var primaryHint: String {
        switch flow.step {
        case .share: return tr("同意上述共享内容和接收方，进入系统权限设置。", "Agrees to what is sent and to whom, then goes to Permissions. Nothing is sent before this.")
        case .firstTry: return tr("结束引导。之后可在设置中修改。", "Finishes setup. You can change all of this in Settings.")
        case .welcome: return tr("开始六步设置。", "Starts setup in six steps.")
        default: return tr("进入下一步。", "Goes to the next step.")
        }
    }

    // MARK: - Layout

    var altimeter: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                OBChute()
                Text("Skydiving").font(.system(size: 17, weight: .bold)).obLabel("Skydiving")
            }
            .padding(.bottom, 26)
            VStack(spacing: 0) {
                ForEach(OnboardingStep.allCases, id: \.self) { step in
                    let current = step == flow.step
                    HStack(spacing: 0) {
                        Text(verbatim: String(step.altitude))
                            .font(OB.mono(11.5, current ? .bold : .medium))
                            .foregroundStyle(current ? OB.accentText : OB.ink2)
                            .frame(width: 42, alignment: .trailing)
                        ZStack {
                            Rectangle().fill(OB.lineStrong).frame(width: 1)
                            if current {
                                OBChute(size: 19).frame(width: 26, height: 26).background(OB.card)
                            } else {
                                Rectangle().fill(step < flow.step ? OB.ink : OB.lineStrong)
                                    .frame(width: step < flow.step ? 12 : 9, height: 1)
                            }
                        }.frame(width: 32)
                        Text(step.name).font(.system(size: 13.5, weight: current ? .bold : .regular))
                            .foregroundStyle(step <= flow.step ? OB.ink : OB.ink2)
                        Spacer(minLength: 0)
                    }
                    .frame(height: 52)
                }
            }
            .accessibilityElement(children: .ignore)
            .obLabel("\(flow.position) · \(flow.step.name) · \(flow.step.altitude) m")
            Spacer()
            Text("ALT \(String(flow.step.altitude)) m").font(OB.mono(11)).foregroundStyle(OB.ink2)
                .padding(.bottom, 9).accessibilityHidden(true)
            OBLanguagePicker(compact: true)
        }
        .foregroundStyle(OB.ink)
        .padding(.horizontal, 22).padding(.top, 36).padding(.bottom, 22)
        .frame(width: 250).background(OB.card)
    }

    var welcome: some View {
        VStack(alignment: .leading, spacing: 16) {
            OBRule()
            Text(tr("界面语言", "Interface language")).font(.system(size: 15, weight: .semibold))
            OBLanguagePicker()
            Text(tr("随时可以在左下角切换语言。系统权限弹窗的语言在下次启动后生效。",
                    "Switch languages at the bottom left at any time. System prompts update on the next launch."))
                .font(.callout).foregroundStyle(OB.ink2)
            OBRule()
        }
        .padding(.top, 26)
    }

    /// A ScrollView in the app (large text never clips); plain in the PNG
    /// renderer, which cannot draw AppKit-backed views.
    @ViewBuilder func scrolling<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        if isStatic {
            content().frame(minHeight: 0, maxHeight: .infinity, alignment: .top).clipped()
        } else {
            ScrollView { content() }.frame(maxHeight: .infinity)
        }
    }

    var header: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(flow.position.uppercased()).font(OB.mono(11.5, .semibold)).tracking(1.2)
                .foregroundStyle(OB.accentText).accessibilityHidden(true)
            Text(copy.title)
                .font(OB.serif(titleSize)).foregroundStyle(OB.ink)
                .fixedSize(horizontal: false, vertical: true)
                .obLabel(copy.title.replacingOccurrences(of: "\n", with: " "))
                .accessibilityAddTraits(.isHeader)
            Text(copy.subtitle)
                .font(.system(size: subtitleSize)).lineSpacing(4)
                .foregroundStyle(OB.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    var footer: some View {
        HStack(spacing: 10) {
            if let note = footerNote {
                Text(note).font(.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if flow.canSkip {
                Button(tr("跳过", "Skip")) { move { $0.skip(facts) } }
                    .buttonStyle(OBTextButton())
                    .obControl(tr("跳过", "Skip"), hint: skipHint)
            }
            if flow.canGoBack {
                Button(tr("上一步", "Back")) { move { $0.back() } }
                    .buttonStyle(OBSecondaryButton()).fixedSize()
                    .keyboardShortcut(.cancelAction)
                    .obControl(tr("上一步", "Back"), hint: tr("返回上一步，也可以按 Esc。", "Goes to the previous step. Esc also goes back."))
            }
            Button(primaryTitle) { primary() }
                .buttonStyle(OBPrimaryButton()).fixedSize()
                .keyboardShortcut(.defaultAction)
                .disabled(!primaryEnabled)
                .obControl(primaryTitle, hint: primaryHint + tr("也可以按回车。", " Return also does this."))
        }
    }

    var skipHint: String {
        if let target = flow.skipTarget(facts) { return tr("保留默认设置，前往“\(target.name)”。", "Keeps the defaults and goes to \(target.name)") }
        return tr("保留默认设置并结束引导。", "Keeps the defaults and finishes setup")
    }

    var footerNote: String? {
        switch flow.step {
        case .welcome: return tr("六步设置，之后都可以修改。", "Six setup steps. Change them later in Settings.")
        case .permissions: return tr("已开启 \(grantedCount)/3 项。返回后自动刷新。", "\(grantedCount) of 3 allowed. Updates when you return.")
        case .firstTry where !flow.canFinish(facts): return tr("请先同意数据共享说明", "Agree to what is sent first")
        default: return nil
        }
    }

    // MARK: - Copy

    struct Copy { let title, subtitle: String }

    var copy: Copy {
        switch flow.step {
        case .welcome:
            return Copy(title: tr("说说你想做什么，\n从这里出发。", "Tell Skydiving what to do.\nStart here."),
                        subtitle: tr("你可以打字，也可以说话。Skydiving 能看着屏幕一步步指引你，也能替你操作。", "Type or speak. Skydiving can guide you through what’s on screen or take action for you."))
        case .model:
            return Copy(title: tr("选一个模型", "Pick your model"), subtitle: tr("模型负责规划每一步。下方列出了数据会发给谁。", "It plans each step. See who gets your data below."))
        case .share:
            return Copy(title: tr("哪些数据会发给谁？", "What is sent, and to whom"), subtitle: tr("同意后才会开始共享。", "Sharing starts only after you agree."))
        case .permissions:
            return Copy(title: tr("让它看得见，\n也点得到。", "Let it see,\nand let it click."),
                        subtitle: tr("权限只授予 Skydiving，无需授予终端。你可以稍后开启，也可以随时在系统设置中关闭。", "Grant access to Skydiving only. You can continue now and change these permissions later in System Settings."))
        case .voice:
            return Copy(title: tr("按住说话，松开核对", "Hold to talk, release to review"), subtitle: tr("回复会显示在屏幕上，你也可以让它读出来。", "Replies appear on screen. You can also hear them aloud."))
        case .modes:
            return Copy(title: tr("四种工作方式", "How it works with you"), subtitle: tr("默认在后台工作。演练和接管可以在输入框中选择。", "Background is the default. Rehearse and Take over are in the command bar."))
        case .firstTry:
            return Copy(title: tr("着陆，试一次", "Try it safely"), subtitle: tr("先用下方的模拟通讯录练习，不会操作你的 Mac。", "The practice directory below leaves your Mac untouched."))
        }
    }

    @ViewBuilder var stepBody: some View {
        switch flow.step {
        case .welcome: welcome
        case .model: modelStep
        case .share: shareStep
        case .permissions: permissionsStep
        case .voice: voiceStep
        case .modes: modesStep
        case .firstTry: firstTryStep
        }
    }

    // MARK: - 2. Model

    enum ModelKind { case chatgpt, openai, other, local, demo }
    static let otherProviders = ["OpenRouter", "DeepSeek", "Qwen", "Doubao", "Anthropic", "Gemini"]

    var kind: ModelKind {
        switch state.provider {
        case ChatGPTPlan.providerName: return .chatgpt
        case "OpenAI": return .openai
        case "Local": return .local
        case "Demo": return .demo
        default: return .other
        }
    }

    var chosen: BrainLaunch.Provider { BrainLaunch.provider(named: state.provider) }
    var hasKey: Bool { chosen.keyAccount.map { state.keyIsSaved($0) } ?? true }

    /// Who receives data with this provider, from the same rule as the
    /// disclosure (Live off, as it is during setup).
    func dataLine(_ provider: String) -> String {
        let model = provider == state.provider ? state.model : BrainLaunch.provider(named: provider).defaultModel
        let r = Disclosure.recipients(provider: provider, model: model, liveProvider: nil,
                                      openAIKey: state.keyIsSaved("OPENAI_API_KEY"),
                                      localBaseURL: state.localBaseURL, voiceLocal: state.voiceStaysLocal)
        return r.isEmpty ? tr("数据留在本机", "Data stays on this Mac") : tr("发给 \(Disclosure.list(r))", "Data goes to \(Disclosure.list(r))")
    }

    func pick(_ name: String) {
        if state.planLoginRunning { state.cancelPlanLogin() }
        let before = state.provider
        state.chooseModel(name)  // restarts a running brain (Run onboarding again)
        if state.provider != before { keyDraft = KeychainDraft() }
    }

    var otherName: String { kind == .other ? state.provider : "OpenRouter" }

    /// Under the Demo model. Not "nothing leaves this Mac": with a saved key,
    /// speech to text and the safety check still go to that company.
    static var demoLine: String { tr("演示模型只在本机展示计划和操作位置。要执行任务，请换用其他模型。", "Demo runs on this Mac and never acts. It previews actions. Choose a real model to run them.") }

    @ViewBuilder var modelStep: some View {
        let cols = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
        LazyVGrid(columns: cols, alignment: .leading, spacing: 9) {
            OBChoiceCard(icon: "bubble.left.and.text.bubble.right.fill", title: tr("ChatGPT 订阅", "ChatGPT plan"),
                         line: state.chatgptSignIn.usable
                            ? tr("通过 Codex 使用订阅，无需 API 密钥。", "Your ChatGPT subscription, through the Codex CLI. No API key.")
                            : state.loginLabel + " · " + state.planSummary,
                         footnote: dataLine(ChatGPTPlan.providerName), selected: kind == .chatgpt,
                         enabled: true) {
                if state.chatgptSignIn.usable { pick(ChatGPTPlan.providerName) }
                else { state.loginChatGPT() }
            }
            OBChoiceCard(icon: "key.fill", title: tr("OpenAI 密钥", "OpenAI key"), line: tr("使用自己的 API 密钥，保存在钥匙串中。", "Your own API key, kept in the Keychain."),
                         footnote: dataLine("OpenAI"), selected: kind == .openai) { pick("OpenAI") }
            OBChoiceCard(icon: "square.grid.2x2.fill", title: tr("其他服务商", "Other providers"), line: tr("支持 DeepSeek、通义千问、豆包、OpenRouter、Anthropic 或 Gemini。", "DeepSeek, Qwen, Doubao, OpenRouter, Anthropic or Gemini."),
                         footnote: dataLine(otherName), selected: kind == .other) { pick(otherName) }
            OBChoiceCard(icon: "desktopcomputer", title: tr("本机模型", "Fully local"), line: tr("使用 Ollama，模型无需密钥。", "Ollama on this Mac. No key, no cloud."),
                         footnote: dataLine("Local"), selected: kind == .local) { pick("Local") }
        }
        modelDetail.padding(.top, 10)
            // Look for a signed-in Codex CLI only when this page shows (runs `codex login status`).
            .onAppear { if state.chatgptSignIn == .unchecked && !isStatic { state.checkChatGPTPlan() } }
    }

    @ViewBuilder var modelDetail: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch kind {
            case .chatgpt:
                HStack(spacing: 10) {
                    OBStatusTag(on: state.chatgptSignIn.usable, onText: tr("已登录", "Signed in"), offText: tr("未登录", "Not signed in"))
                    Text(state.chatgptSignIn.summary).font(.callout).foregroundStyle(OB.ink2)
                    Button(tr("重新检查", "Check again")) { state.checkChatGPTPlan() }.buttonStyle(OBTextButton(accent: true))
                        .obControl(tr("重新检查", "Check again"), hint: tr("重新检查 Codex CLI 的登录状态。", "Asks the Codex CLI again whether it is signed in"))
                }
            case .openai, .other:
                if kind == .other {
                    OBSegments(label: tr("服务商", "Provider"),
                               options: Self.otherProviders.map { ($0, BrainLaunch.provider(named: $0).displayName) },
                               selection: Binding(get: { state.provider }, set: { pick($0) }),
                               compact: true)
                }
                keyRow
            case .local:
                Text(tr("请先安装 Ollama 并下载所选模型。Skydiving 不会自动下载。", "Install Ollama and pull the model once. Skydiving never downloads it for you."))
                    .font(.callout).foregroundStyle(OB.ink2)
            case .demo:
                HStack(spacing: 10) {
                    OBStatusTag(on: true, onText: tr("演示模型", "Demo model"))
                    Text(Self.demoLine).font(.callout).foregroundStyle(OB.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 10) {
                if kind == .openai || kind == .other || kind == .local { modelRow }
                Spacer(minLength: 0)
                if kind != .demo {
                    Button(tr("先试试演示模型", "Just looking? Use the Demo model")) { pick("Demo") }
                        .buttonStyle(OBTextButton(accent: true))
                        .obControl(tr("先试试演示模型", "Just looking? Use the Demo model"), hint: tr("用预设脚本演示，无需密钥或联网。", "A scripted model with no key and no network, for a first look"))
                }
            }
        }
    }

    @ViewBuilder var keyRow: some View {
        if let account = chosen.keyAccount {
            HStack(spacing: 10) {
                if hasKey && !keyDraft.replacing {
                    OBStatusTag(on: true, onText: tr("密钥已存入钥匙串", "Key saved in Keychain"))
                    Button(tr("替换", "Replace")) { keyDraft.beginReplacement() }.buttonStyle(OBTextButton(accent: true))
                        .obControl(tr("替换密钥", "Replace key"), hint: tr("粘贴新的 \(chosen.name) 密钥。", "Paste a new \(chosen.name) key"))
                } else {
                    Group {
                        if isStatic {
                            OBFieldLook(text: tr("粘贴 \(chosen.name) 密钥", "Paste your \(chosen.name) key"), placeholder: true)
                        } else {
                            SecureField(tr("粘贴 \(chosen.name) 密钥", "Paste your \(chosen.name) key"), text: $keyDraft.value)
                                .textFieldStyle(.roundedBorder).font(.body)
                                .onSubmit(saveKey)
                        }
                    }
                    .obControl(tr("\(chosen.name) API 密钥", "\(chosen.name) API key"), hint: tr("按回车存入登录钥匙串，不写入文件。", "Saved to the login Keychain, never to a file. Return saves it."))
                    Button(tr("保存密钥", "Save key"), action: saveKey).buttonStyle(OBSecondaryButton()).disabled(!keyDraft.canSave)
                        .obControl(tr("保存密钥", "Save key"), hint: tr("将密钥存入登录钥匙串。", "Saves the key to the login Keychain"))
                }
            }
            if keyDraft.saveFailed {
                Label(tr("未能存入钥匙串，请重试。", "Could not save to Keychain. Try again."), systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(OB.ink)
            }
            Text(tr("在 \(chosen.keyHint) 获取。钥匙串账户为 \(account)。", "Get one at \(chosen.keyHint). Saved as \(account) in Keychain."))
                .font(.callout).foregroundStyle(OB.ink2)
        }
    }

    var modelRow: some View {
        HStack(spacing: 10) {
            Text(tr("模型", "Model")).font(.system(.callout, weight: .semibold)).foregroundStyle(OB.ink2)
            Group {
                if isStatic {
                    OBFieldLook(text: state.model, mono: true).frame(width: 178)
                } else {
                    TextField(tr("模型", "Model"), text: $state.model).font(.system(.body, design: .monospaced))
                        .textFieldStyle(.roundedBorder).frame(width: 178)
                        .onSubmit { state.applyBrainSettings() }  // as in Settings: a running brain picks it up
                }
            }
            .obControl(tr("模型名称", "Model name"), hint: tr("输入 \(chosen.name) 的模型编号，也可保留默认值。", "The model id for \(chosen.name). The default is fine."))
        }
    }

    func saveKey() {
        guard let account = chosen.keyAccount else { return }
        if keyDraft.save(using: { KeychainStore.save($0, account: account) }) {
            state.keySaved(account: account)
        }
    }

    // MARK: - 3. What is sent

    @ViewBuilder var shareStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            // The disclosure itself, word for word (Disclosure.firstRun).
            Text(state.disclosureText)
                .font(.system(.title3, weight: .medium)).foregroundStyle(OB.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .obLabel(state.disclosureText)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 7).fill(OB.card))
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2).fill(OB.action).frame(width: 4).padding(.vertical, 14)
                        .accessibilityHidden(true)
                }
            if let new = state.disclosureNewLine {
                Label(new, systemImage: "exclamationmark.circle.fill")
                    .font(.system(.body, weight: .semibold)).foregroundStyle(OB.ink)
            }
            HStack(spacing: 12) {
                Text(tr("共享范围", "Share")).font(.system(.callout, weight: .semibold)).foregroundStyle(OB.ink2)
                OBSegments(label: tr("共享范围", "Share"), options: [(CaptureMode.screen, tr("整个屏幕", "Whole screen")), (CaptureMode.app, tr("私密模式 · 单个应用", "Private mode: one app"))],
                           selection: $state.captureMode)
            }
            if state.captureMode == .app {
                privateAppRow
                Text(state.sendingText + tr("。", ".")).font(.callout).foregroundStyle(OB.ink2)
            } else {
                Text(Disclosure.privateModeHint + tr("现在就能开启，之后也可以在“设置”的“隐私与确认”中开启。", " Turn it on here or later in Settings > Privacy."))
                    .font(.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var privateAppRow: some View {
        HStack(spacing: 10) {
            Text(tr("共享的应用", "App to share")).font(.system(.callout, weight: .semibold)).foregroundStyle(OB.ink2)
            Group {
                if isStatic {
                    OBFieldLook(text: state.privateApp.isEmpty ? tr("选择应用", "Pick an app") : state.privateApp, placeholder: state.privateApp.isEmpty,
                                menu: true).frame(width: 178)
                } else {
                    Picker(tr("共享的应用", "App to share"), selection: $state.privateApp) {
                        Text(tr("选择应用", "Pick an app")).tag("")
                        ForEach(apps, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden().frame(width: 178)
                }
            }
            .obControl(tr("私密模式下共享的应用", "App to share in Private mode"), hint: tr("只发送这个应用的窗口，其余区域会被遮住。", "Only this app's windows are sent. The rest is blacked out."))
        }
    }

    // MARK: - 4. Permissions

    var axGranted: Bool { previewGrants?[0] ?? perms.accessibility }
    var screenGranted: Bool { previewGrants?[1] ?? perms.screen }
    var micGranted: Bool { previewGrants?[2] ?? (mic.status == .authorized) }
    var grantedCount: Int { [axGranted, screenGranted, micGranted].filter { $0 }.count }

    var permissionsStep: some View {
        VStack(spacing: 0) {
            OBRule()
            permissionRow("01", name: tr("屏幕录制", "Screen Recording"),
                          why: tr("看到屏幕上的内容，才知道该点哪里。", "See what’s on your screen to find where to click."),
                          granted: screenGranted) {
                PermissionsModel.open("Privacy_ScreenCapture")
            }
            permissionRow("02", name: tr("辅助功能", "Accessibility"),
                          why: tr("替你点按钮、打字。你可以随时接手。", "Press buttons and type for you. Take back control at any time."),
                          granted: axGranted) {
                PermissionsModel.open("Privacy_Accessibility")
            }
            permissionRow("03", name: tr("麦克风", "Microphone"),
                          why: tr("按住说话键时听你说话。打字无需开启。", "Hear you while you hold the talk keys. Optional for typing."),
                          note: micNote, granted: micGranted, request: mic.status == .notDetermined) {
                Task { await mic.resolve { PermissionsModel.open("Privacy_Microphone") } }
            }
            .disabled(mic.requesting)
        }
    }

    var micNote: String? {
        switch mic.status {
        case .denied: return tr("请到“隐私与安全性”里的“麦克风”开启。", "Turn on Skydiving in Privacy & Security > Microphone.")
        case .restricted: return tr("这台 Mac 限制了麦克风访问。", "Your Mac restricts microphone access.")
        default: return nil
        }
    }

    @ViewBuilder func permissionRow(_ number: String, name: String, why: String, note: String? = nil,
                       granted: Bool, request: Bool = false, action: @escaping () -> Void) -> some View {
        HStack(spacing: 14) {
            Text(number).font(OB.mono(12)).foregroundStyle(OB.ink2).frame(width: 28, alignment: .leading).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.system(size: 15, weight: .semibold)).foregroundStyle(OB.ink)
                Text(why).font(.system(size: 13)).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
                if let note { Text(note).font(.callout).foregroundStyle(OB.ink) }
            }
            .accessibilityElement(children: .ignore)
            .obLabel("\(name): " + (granted ? tr("已开启", "allowed") : tr("未开启", "not allowed yet")) + tr("。", ". ") + why + " " + (note ?? ""))
            Spacer(minLength: 4)
            if granted {
                OBStatusTag(on: true, onText: tr("已开启", "Allowed")).accessibilityHidden(true)
            } else {
                Button(request ? tr("允许", "Allow") : tr("去开启", "Turn on"), action: action)
                    .buttonStyle(OBSecondaryButton()).fixedSize()
                    .obControl(request ? tr("允许使用\(name)", "Allow \(name)") : tr("在系统设置中开启\(name)", "Open System Settings for \(name)"),
                               hint: request ? tr("打开系统授权提示。", "macOS asks you once.") : tr("打开隐私与安全性中的\(name)，请开启 Skydiving。", "Opens Privacy & Security > \(name). Turn on Skydiving there."))
            }
        }
        .padding(.vertical, 15)
        OBRule()
    }

    // MARK: - 5. Voice

    @ViewBuilder var voiceStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Text(tr("按住", "Hold")).font(.system(.title3, weight: .semibold)).foregroundStyle(OB.ink)
                if state.companion.talk == .defaultTalk {
                    OBKeycap(text: "⌃ control")
                    Text("+").font(.title3).foregroundStyle(OB.ink2)
                    OBKeycap(text: tr("空格", "space"))
                } else {
                    OBKeycap(text: state.companion.talk.display)
                }
                Text(tr("在任意应用里说话。", "to talk, in any app.")).font(.system(.title3, weight: .semibold)).foregroundStyle(OB.ink)
            }
            .accessibilityElement(children: .ignore)
            .obLabel(tr("在任意应用里按住 \(state.companion.talk.words) 说话。可在设置中修改快捷键。", "Hold \(state.companion.talk.words) to talk, in any app. Change it in Settings > Shortcuts."))

            MandarinChoice(state: state)
            if !state.macMandarin {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Text(tr("语音转文字", "Speech to text")).font(.system(.body, weight: .semibold)).foregroundStyle(OB.ink).frame(width: 130, alignment: .leading)
                        OBSegments(label: tr("语音转文字", "Speech to text"), options: [(true, tr("在本机", "On this Mac")), (false, tr("云端", "Cloud"))],
                                   selection: Binding(get: { state.voiceLocal }, set: { state.setVoiceLocal($0) }))
                    }
                    Text(state.voiceLocal
                         ? tr("使用本机语音识别。首次使用请按 README 配置。实时模式将保持关闭。", "Whisper on this Mac turns speech into text. Set it up once (README: Voice that stays on your Mac). Live stays off.")
                         : tr("语音会随请求一起发送给数据共享说明中列出的服务商。", "Your voice is sent with your request, to the companies on the previous screen."))
                        .font(.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                OBSwitch(title: tr("朗读回复", "Also speak replies"), detail: tr("默认关闭。开启后，屏幕上的文字回复也会读出来。", "Off by default. Answers are always written on screen; this reads them out loud too."),
                         isOn: $state.voiceOn, hint: tr("切换朗读功能。无论是否开启，文字回复都会显示。", "Turns spoken replies on or off. Answers stay written on screen either way."))
                if state.voiceOn {
                    HStack(spacing: 12) {
                        Text(tr("朗读声音", "Voice")).font(.system(.body, weight: .semibold)).foregroundStyle(OB.ink).frame(width: 130, alignment: .leading)
                        OBSegments(label: tr("回复使用的声音", "Reply voice"), options: [(SpeechSettings.Engine.system, tr("在本机", "On this Mac")), (.openai, "OpenAI")],
                                   selection: Binding(get: { state.voiceEngine }, set: { e in
                                       state.voiceEngine = e
                                       state.voiceName = ""
                                   }))
                    }
                    HStack(spacing: 12) {
                        Button { state.playTestReply() } label: {
                            Label(tr("试听回复", "Play a test reply"), systemImage: "speaker.wave.2.fill").labelStyle(.titleAndIcon)
                        }
                        .buttonStyle(OBSecondaryButton())
                        .obControl(tr("试听回复", "Play a test reply"), hint: tr("用选定的声音朗读一句示例，无需麦克风。", "Speaks one sample line in the chosen voice. No microphone needed."))
                        Text(voiceNote).font(.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    var voiceNote: String {
        if state.voiceEngine == .system { return tr("由本机朗读，无需外发文字。", "Spoken on this Mac. Nothing leaves it.") }
        return state.keyIsSaved("OPENAI_API_KEY")
            ? tr("每条回复的文字都会发送给 OpenAI。", "Each reply's text goes to OpenAI.") : tr("需要 OpenAI 密钥。未配置时使用本机朗读。", "Needs an OpenAI key. Until then it speaks on this Mac.")
    }

    // MARK: - 6. Modes

    @ViewBuilder var modesStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                OBChoiceCard(icon: "sparkles", title: InputMode.background.title,
                             line: tr("在应用里替你操作，不占用你的鼠标。", "Acts in your apps while you keep working. Your pointer stays put."),
                             footnote: tr("默认", "Default"), selected: state.mode == .background) { state.mode = .background }
                OBChoiceCard(icon: "hand.point.up.left.fill", title: InputMode.guide.title,
                             line: tr("用文字和标记指路，由你自己点击。", "Explains, points and draws. You do the clicking."),
                             footnote: tr("只指引，不操作", "Never acts"), selected: state.mode == .guide) { state.mode = .guide }
            }
            .fixedSize(horizontal: false, vertical: true)
            ForEach([InputMode.dryRun, .drive], id: \.self) { mode in
                HStack {
                    Text(mode.title).font(.headline).foregroundStyle(OB.ink).frame(width: 90, alignment: .leading)
                    Text(mode.note).font(.callout).foregroundStyle(OB.ink2)
                }.accessibilityElement(children: .combine).obLabel(mode.title + " · " + mode.note)
            }
            VStack(alignment: .leading, spacing: 10) {
                OBSwitch(title: tr("私密模式", "Private mode"), detail: tr("只共享选定的应用，遮住其他内容。", "Shares one app you pick. Everything else is blacked out."),
                         isOn: Binding(get: { state.captureMode == .app }, set: { state.captureMode = $0 ? .app : .screen }),
                         hint: tr("只发送所选应用的窗口。", "Sends only one app's windows instead of the whole screen"))
                if state.captureMode == .app { privateAppRow }
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 7).fill(OB.card))
            VStack(alignment: .leading, spacing: 10) {
                safetyRow(lead: HStack(spacing: 6) { OBKeycap(text: "esc"); OBKeycap(text: "esc") },
                          text: tr("随时连按两次 Esc 停止所有操作。", "Press Esc twice to stop everything, any time."),
                          spoken: tr("随时连按两次 Escape 停止所有操作。", "Press Escape twice to stop everything, any time."))
                safetyRow(lead: Image(systemName: "hand.raised.fill").font(.system(size: 20, weight: .semibold)).foregroundStyle(OB.ink),
                          text: !state.confirmRisky ? tr("免确认执行已开启。风险操作可能直接执行。", "Confirmations are off. Risky actions can run immediately.") : tr("发送、删除、购买、付款或输入密码等风险操作前会先请你确认。",
                                   "Skydiving asks first before sending, deleting, paying or entering a password."))
            }
        }
    }

    func safetyRow<Lead: View>(lead: Lead, text: String, spoken: String? = nil) -> some View {
        HStack(spacing: 14) {
            lead.frame(width: 108).accessibilityHidden(true)
            Text(text).font(.system(.body, weight: .semibold)).foregroundStyle(OB.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .obLabel(spoken ?? text)
    }

    // MARK: - 7. First try

    @ViewBuilder var firstTryStep: some View {
        VStack(alignment: .leading, spacing: 7) {
            PracticeStage(phase: guide).accessibilityHidden(true)
            HStack(spacing: 12) {
                Button { runGuide() } label: {
                    Label(guide == .idle ? tr("看演示", "Show me") : tr("再试一次", "Run again"), systemImage: "play.fill").labelStyle(.titleAndIcon)
                }
                .buttonStyle(OBSecondaryButton())
                .disabled(guide.running)
                .obControl(guide == .idle ? tr("看演示", "Show me") : tr("再试一次", "Run again"),
                           hint: tr("搜索上方的模拟通讯录，不会操作你的 Mac。", "Skydiving searches a practice directory in the picture above. Nothing on your Mac is touched."))
                Text(guide.caption).font(.system(.body, weight: .medium)).foregroundStyle(OB.ink2)
                    .obLabel(tr("练习：\(guide.caption)", "Practice: \(guide.caption)"))
            }
            HStack(spacing: 10) {
                Button(hasKey ? tr("在你的屏幕上演练", "Try a dry run on your screen") : tr("在你的屏幕上演练“向下滚动”", "Try “\(AppState.instantDemoText)” on your screen")) {
                    hasKey ? state.runDemo() : state.runInstantDemo()
                }
                .buttonStyle(OBTextButton(accent: true))
                .disabled(!flow.maySend(facts) || state.demo == .running)
                .obControl(hasKey ? tr("在你的屏幕上演练", "Try a dry run on your own screen") : tr("在你的屏幕上演练向下滚动", "Try \(AppState.instantDemoText) on your screen"),
                           hint: tr("在真实屏幕上演练，只规划，不点击。", "Dry run: Skydiving looks and plans on your real screen, and clicks nothing. Uses the model you picked."))
                if let line = demoLine { Text(line).font(.callout).foregroundStyle(OB.ink2).lineLimit(2) }
            }
            VStack(spacing: 12) {
                OBSwitch(title: tr("登录时打开 Skydiving", "Open Skydiving at login"), detail: launchNote,
                         isOn: Binding(get: { launchAtLogin }, set: { on in
                             state.loginItem.set(on)
                             launchAtLogin = state.loginItem.isOn
                             launchNote = state.loginItem.note
                         }), hint: tr("登录 Mac 时自动打开 Skydiving。", "Starts Skydiving when you log in"))
                OBSwitch(title: tr("记住我最近的任务", "Remember my recent tasks"), detail: tr("保存在本机。每次请求会附上简短摘要。", "Kept on this Mac. A short summary goes with each request."),
                         isOn: $state.companion.memoryEnabled, hint: tr("记住最近的任务和你说过的偏好。", "Memory of your recent tasks and stated preferences"))
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 7).fill(OB.card))
            openLine

        }
    }

    /// How to open the command box later, also when the menu-bar icon hides behind the notch.
    /// Only a shortcut that works on this Mac is offered; a clash is said plainly.
    var openLine: some View {
        let open = state.workingOpenShortcut
        let fallback = tr("点击菜单栏的降落伞图标，或从访达重新打开 Skydiving。", "Open Skydiving any time from its menu-bar icon, or open the app again from Finder.")
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if let open { OBKeycap(text: open.display) }
                Text(open == nil ? fallback : tr("随时打开输入框，菜单栏图标隐藏时也能使用。", "opens Skydiving from any app, even when its menu-bar icon is hidden."))
                    .font(.system(.body, weight: .semibold)).foregroundStyle(OB.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = state.openShortcutNote {
                Label(note, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(OB.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .obLabel((open.map { tr("在任意应用按 \($0.words) 打开 Skydiving，菜单栏图标隐藏时也可使用。", "Press \($0.words) to open Skydiving from any app, even when its menu-bar icon is hidden.") }
                  ?? fallback) + (state.openShortcutNote.map { " " + $0 } ?? ""))
    }

    var demoLine: String? {
        switch state.demo {
        case .idle: return nil
        case .running: return state.brainNote ?? tr("正在根据屏幕内容规划", "Planning on your screen")
        case .done(let n, _): return state.demoInstant ? tr("演练结束，没有实际操作。", "Ran instantly. Dry run, nothing moved.") : tr("规划了 \(n) 步，没有实际点击。", "Planned \(n) step\(n == 1 ? "" : "s"). Nothing was clicked.")
        case .failed(let why): return why
        }
    }

    func runGuide() {
        guideTask?.cancel()
        guideTask = Task { @MainActor in
            for phase in GuidePhase.script {
                withAnimation(reduceMotion ? nil : .spring(response: 0.6, dampingFraction: 0.8)) { guide = phase }
                AccessibilityNotification.Announcement(phase.caption).post()
                do { try await Task.sleep(for: .milliseconds(reduceMotion ? 700 : 1100)) } catch { return }
            }
            if state.voiceOn { state.playTestReply(tr("找到一个结果，Jev Lindqvist。", "Found one result: Jev Lindqvist.")) }
        }
    }

}

// MARK: - The practice run

/// The scripted first try: Background mode on a practice directory drawn in
/// the window. No model, no capture, no event is posted.
enum GuidePhase: Int, CaseIterable {
    case idle, asked, clickField, typing, pressSearch, done

    static let script: [GuidePhase] = [.asked, .clickField, .typing, .pressSearch, .done]

    var running: Bool { self != .idle && self != .done }

    var caption: String {
        switch self {
        case .idle: return tr("看看它如何搜索模拟通讯录。", "Watch it search a practice app.")
        case .asked: return tr("你说，在通讯录里找 Jev。", "You said: search the directory for Jev.")
        case .clickField: return tr("正在点击搜索框", "Clicking the search field")
        case .typing: return tr("正在输入 Jev", "Typing Jev")
        case .pressSearch: return tr("正在点击搜索", "Pressing Search")
        case .done: return tr("找到了。你的鼠标一直没动。", "Done. Your pointer never moved.")
        }
    }
}

// MARK: - Environment

private struct OnboardingStaticKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// True while rendering onboarding to PNG: AppKit-backed controls are
    /// drawn as lookalikes, which ImageRenderer can draw.
    var onboardingStatic: Bool {
        get { self[OnboardingStaticKey.self] }
        set { self[OnboardingStaticKey.self] = newValue }
    }
}

/// A text field or menu drawn in SwiftUI (PNG renderer only).
struct OBFieldLook: View {
    let text: String
    var placeholder = false
    var mono = false
    var menu = false
    var body: some View {
        HStack {
            Text(text).font(mono ? .system(.body, design: .monospaced) : .body)
                .foregroundStyle(placeholder ? OB.ink2 : OB.ink).lineLimit(1)
            Spacer(minLength: 4)
            if menu { Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(OB.ink2) }
        }
        .padding(.horizontal, 8).frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 6).fill(OB.surface))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(OB.line, lineWidth: 1))
    }
}

struct MandarinChoice: View {
    @ObservedObject var state: AppState
    var body: some View {
        OBSwitch(title: tr("本机普通话识别", "On-device Mandarin"),
                 detail: tr("使用 macOS 26 及以上版本的普通话听写资源。只把文字发给模型，不上传录音。关闭后可选择其他识别方式。",
                            "Uses installed Mandarin speech assets on macOS 26 or later. Only text goes to your model. Turn off for other engines."),
                 isOn: $state.macMandarin, hint: tr("使用本机识别普通话。", "Use your Mac to transcribe Mandarin."))
    }
}
