import FreefallClient
import FreefallCore
import SwiftUI

/// The centred command bar. The historical name keeps the shot and menu entry points stable.
struct PopoverView: View {
    @ObservedObject var state: AppState
    var openSettings: () -> Void = {}
    var openHistory: () -> Void = {}
    var dismiss: () -> Void = {}
    @ObservedObject private var language = LanguageStore.shared
    @FocusState var askFocused: Bool
    @Environment(\.onboardingStatic) private var isStatic

    var body: some View {
        VStack(spacing: 0) {
            askField.padding(.horizontal, 22).disabled(state.localBusy)
            mode.padding(.horizontal, 22)
            if isStatic {
                details
            } else {
                ViewThatFits(in: .vertical) {
                    details.fixedSize(horizontal: false, vertical: true)
                    ScrollView { details }.frame(height: 300)
                }
                .frame(maxHeight: 300)
                .fixedSize(horizontal: false, vertical: true)
            }
            OBRule()
            footer.padding(.horizontal, 22).padding(.vertical, 9)
        }
        .frame(width: 660)
        .background(OB.surface)
        .clipShape(RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(OB.lineStrong))
        .id(language.drawn)
        .onAppear { askFocused = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { event in
            if event.object is CommandPanel { askFocused = true }
        }
        .onExitCommand {
            if state.listening || state.transcribing { state.cancelDictation() }
            else { state.discardCorrection(); dismiss() }
        }
    }

    var details: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let note = state.voiceFeedback {
                HStack {
                    Text(note).font(T.callout).foregroundStyle(OB.ink).lineLimit(3).textSelection(.enabled)
                    Spacer()
                    Button(tr("收起", "Dismiss")) { state.voiceFeedback = nil; state.localFeedback = nil; state.lastDocument = nil; state.floatingNotice = nil }.buttonStyle(LinkButton())
                }
            }
            if let url = state.lastDocument {
                Button(tr("在访达中显示文件", "Reveal file in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }.buttonStyle(LinkButton())
            }
            if state.pendingCorrection != nil { CorrectionEditor(state: state, close: dismiss) }
            else if state.chatDraft != nil || state.documentDraft != nil { DraftEditor(state: state) }
            if let note = state.brainNote, state.status != .connected { brainProblem(note) }
            if state.status == .connected { sending }
            if state.chatDraft == nil && state.documentDraft == nil, let offer = state.modelOffer { modelOffer(offer) }
            if let note = state.talkMovedNote ?? state.shortcutNote {
                shortcutNotice(note, dismissable: state.talkMovedNote != nil)
            }
            if let note = state.updateNote { updateNotice(note) }
            if state.chatDraft == nil && state.documentDraft == nil, let a = state.answer { answerCard(a) }
            if let t = state.current { now(t) }
        }
        .padding(.horizontal, 22).padding(.bottom, 10)
    }

    var statusText: (String, Color) {
        if state.localBusy { return (tr("正在处理", "Working"), OB.accentText) }
        if state.transcriptIsFinal { return (state.transcriptAwaitsReview ? tr("请核对语音", "Review dictation") : tr("即将发送", "Sending"), OB.accentText) }
        if state.transcribing { return (tr("正在识别", "Transcribing"), OB.accentText) }
        if state.listening { return (BuddyState.listening.word, OB.accentText) }
        switch state.status {
        case .off: return (tr("未连接", "Not connected"), P.ink3)
        case .connecting: return (tr("连接中", "Connecting"), P.hold)
        case .unreachable: return (tr("连接失败", "Not reachable"), P.cutaway)
        case .connected:
            let s = state.menuBarActivity.displayLabel
            return s == .idle ? (tr("就绪", "Ready"), P.landed) : (s.word, s.dot)
        }
    }

    /// Why the brain is not there, in plain words, with a retry.
    func brainProblem(_ note: String) -> some View {
        let failed: Bool = { if case .unreachable = state.status { return true }; return false }()
        return HStack(alignment: .top, spacing: 8) {
            if failed {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(P.cutaway)
            } else {
                ProgressView().controlSize(.mini)
            }
            Text(note).font(T.callout).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
            if failed { Button(tr("重试", "Retry")) { state.connect() }.buttonStyle(LinkButton()) }
        }
        .accessibilityElement(children: .combine)
    }

    /// The selected model cannot do real work (the Demo model, or no key):
    /// say so plainly and offer one click to a model that can.
    func modelOffer(_ offer: ModelChoice.Offer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(P.hold)
                Text(offer.note).font(T.callout).foregroundStyle(P.ink).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            HStack(spacing: 10) {
                Button(offer.title) { if !state.acceptModelOffer() { openSettings() } }.buttonStyle(PrimaryButton())
                if offer.provider != nil {
                    Button(tr("其他模型", "Other models")) { openSettings() }.buttonStyle(LinkButton())
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).stroke(P.hold.opacity(0.6), lineWidth: 1))
        .onAppear { if state.chatgptSignIn == .unchecked { state.checkChatGPTPlan() } }
    }

    /// What streams, and to whom, while connected.
    var sending: some View {
        HStack(spacing: 6) {
            Circle().fill(P.canopy).frame(width: 6, height: 6)
            Text(state.sendingText).font(T.callout).foregroundStyle(P.ink2).lineLimit(2)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    func submit() {
        guard !state.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // A correction is a review, not a reason to close its editor.
        let correction = state.activeDesktopTask || state.pendingCorrection != nil || state.dictationIsCorrection
        if !correction { dismiss() }
        state.ask(state.draft)
    }

    var askField: some View {
        HStack(spacing: 13) {
            OBChute(size: 25)
            let placeholder = tr("想让 Skydiving 做什么？", "What would you like Skydiving to do?")
            Group {
                if isStatic {
                    Text(state.draft.isEmpty ? placeholder : state.draft).lineLimit(1)
                } else {
                    TextField(placeholder, text: $state.draft)
                        .textFieldStyle(.plain).focused($askFocused).onSubmit(submit)
                        .accessibilityLabel(placeholder)
                }
            }
            .font(.system(size: 18, weight: .medium)).foregroundStyle(OB.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { state.listening ? state.stopListening(from: .button) : state.startListening(from: .button) } label: {
                Image(systemName: state.listening ? "mic.fill" : "mic")
                    .foregroundStyle(state.listening ? OB.accentText : OB.ink)
                    .frame(width: 32, height: 32).overlay(Circle().stroke(OB.lineStrong))
            }
            .buttonStyle(.plain)
            .disabled(state.transcribing || state.live)
            .accessibilityLabel(state.listening ? tr("结束听写并核对", "Finish and review") : tr("说话", "Talk"))
            .help(state.listening ? tr("点击结束录音并核对", "Click to finish and review") : tr("按住 \(state.companion.talk.display) 说话", "Hold \(state.companion.talk.display) to talk"))
            Button(action: submit) {
                Image(systemName: "arrow.up").font(.system(size: 15, weight: .bold))
                    .foregroundStyle(OB.actionText).frame(width: 32, height: 32).background(OB.action, in: Circle())
            }
            .buttonStyle(.plain).disabled(state.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityLabel(tr("发送指令", "Send request"))
        }
        .frame(height: 72)
    }

    /// Under the talk hint: the shortcut was changed for this Mac, or the
    /// chosen one is held by macOS or another app (also in Settings > Shortcuts).
    func shortcutNotice(_ note: String, dismissable: Bool) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "keyboard").font(.system(size: 10)).foregroundStyle(P.hold)
            Text(note).font(T.caption).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if dismissable {
                Button(tr("知道了", "OK")) { state.talkMovedNote = nil }.buttonStyle(LinkButton())
            } else {
                Button(tr("修改", "Change")) { openSettings() }.buttonStyle(LinkButton())
            }
        }
    }

    /// The opt-in daily check found a newer release: it only tells, the user downloads.
    func updateNotice(_ note: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "arrow.down.circle").font(.system(size: 10)).foregroundStyle(P.sky)
            Text(note).font(T.caption).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(tr("下载…", "Download…")) { state.openUpdate() }.buttonStyle(LinkButton())
            Button(tr("稍后", "Later")) { state.updateNote = nil }.buttonStyle(LinkButton())
        }
        .accessibilityElement(children: .contain)
    }

    var mode: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .bottom, spacing: 19) {
                ForEach(InputMode.allCases, id: \.self) { mode in
                    let selected = state.mode == mode
                    let locked = mode == .drive && !state.driveConsent
                    Button { state.mode = mode } label: {
                        HStack(spacing: 4) {
                            Text(mode.title).font(.system(size: 13.5, weight: selected ? .bold : .medium))
                            if locked { Image(systemName: "lock").font(.system(size: 10)) }
                        }
                        .foregroundStyle(selected ? OB.ink : OB.ink2)
                        .padding(.bottom, 11)
                        .overlay(alignment: .bottom) {
                            if selected { Rectangle().fill(OB.accentText).frame(height: 2) }
                        }
                    }
                    .buttonStyle(.plain).disabled(locked)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(locked ? tr("先在“隐私与确认”中允许接管", "Enable Take over in Privacy & confirmation first") : mode.note)
                }
                if !isStatic {
                    Button {
                        let text = state.draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        let goals = LanePlan.split(text) ?? [text, ""]
                        state.openLanes(goals: goals)
                        if state.laneBoard != nil { state.draft = ""; dismiss() }
                    } label: {
                        Label(tr("并行", "Parallel"), systemImage: "square.grid.2x2")
                            .font(T.label).padding(.bottom, 11).foregroundStyle(OB.accentText)
                    }
                    .buttonStyle(.plain).disabled(!state.canOpenLanes)
                    .help(tr("后台模式下，为不同应用各分配一项独立任务。", "In Background, assign an independent task to each app."))
                }
                Spacer(minLength: 4)
                Button(action: openSettings) {
                    Text(state.modelDisplay).font(OB.mono(11.5)).foregroundStyle(OB.ink2)
                        .lineLimit(1).truncationMode(.middle).padding(.bottom, 11)
                }.buttonStyle(.plain).help(tr("模型设置", "Model settings"))
            }
            OBRule()
            Text(BrainLaunch.provider(named: state.provider).scripted && state.mode != .guide
                 ? tr("演示模型只展示计划，不会点击或打字。", "The Demo model plans without clicking or typing.")
                 : state.mode.title + " · " + state.mode.note)
                .font(.system(size: 13)).foregroundStyle(OB.ink2)
                .padding(.vertical, 12)
        }
    }

    /// The latest answer in words: copy it, or type it into the field you were in.
    func answerCard(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(text: tr("回复", "Answer"), trailing: AnyView(Button(tr("收起", "Dismiss")) { state.answer = nil; if case .reply = state.floatingNotice { state.floatingNotice = nil } }.buttonStyle(LinkButton())))
            Text(text).font(T.body).foregroundStyle(P.ink).lineLimit(6).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                Button(tr("复制", "Copy")) { state.copyAnswer() }.buttonStyle(SecondaryButton())
                Button(tr("插入", "Insert")) { state.insertAnswer() }.buttonStyle(SecondaryButton())
                    .disabled(state.insertPending)
                    .help(tr("通过安全检查后，按当前模式把回复插入之前的输入框。", "Types the answer into the field you were in, through the safety checks, in the current mode."))
                Spacer()
                if let note = state.answerNote { Text(note).font(T.caption).foregroundStyle(P.ink2) }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
    }

    func now(_ t: TaskRecord) -> some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { ctx in
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(text: tr("当前任务", "Now"))
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text(t.title).font(T.headline).foregroundStyle(P.ink).lineLimit(1)
                        Spacer()
                        Text(elapsed(t.duration)).font(T.mono.monospacedDigit()).foregroundStyle(P.ink2)
                        Button { state.stop() } label: {
                            HStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 1.5).fill(P.cutaway).frame(width: 7, height: 7)
                                Text(tr("停止", "Stop")).font(T.label).foregroundStyle(P.ink)
                            }
                            .padding(.horizontal, 7).frame(height: 22)
                            .background(Capsule().fill(P.surface))
                            .overlay(Capsule().stroke(P.hairlineStrong, lineWidth: 0.5))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(tr("停止任务", "Stop task"))
                    }
                    .padding(.bottom, 8)
                    ZStack(alignment: .topLeading) {
                        Rectangle().fill(P.hairlineStrong).frame(width: 1).padding(.leading, 7.5).padding(.vertical, 8)
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(t.steps) { s in
                                stepRow(s, caption: t.caption(for: s), time: ctx.date.timeIntervalSinceReferenceDate)
                                    .transition(.move(edge: .top).combined(with: .opacity))
                            }
                        }
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
                .animation(Theme.Motion.soft, value: t.steps)
            }
        }
    }

    func stepRow(_ s: Step, caption: String, time: Double) -> some View {
        HStack(spacing: 8) {
            StepGlyph(status: s.status, time: time).background(Circle().fill(P.surfaceSunken))
            Text(caption).font(s.status == .active || s.status == .waiting ? T.headline : T.body)
                .foregroundStyle(s.status == .todo ? P.ink3 : P.ink).lineLimit(1)
            Spacer()
            if s.status == .waiting {
                Text(tr("\(state.countdown) 秒后取消", "in \(state.countdown) s")).font(T.mono).foregroundStyle(P.hold)
            } else if s.totalMs > 0 {
                Text(String(format: "%.1f s", s.totalMs / 1000)).font(T.mono.monospacedDigit()).foregroundStyle(P.ink3)
            }
        }
        .frame(height: 24)
        .accessibilityElement(children: .combine)
        .accessibilityValue("\(s.status.rawValue), \(String(format: "%.1f", s.totalMs / 1000)) seconds")
    }

    var footer: some View {
        HStack(spacing: 12) {
            Circle().fill(statusText.1).frame(width: 6, height: 6)
            Text(statusText.0).font(T.caption)
            if state.listening {
                Text(state.talkTrigger == .button ? tr("再点麦克风结束", "Click mic again to finish") : state.releaseLabel)
                    .font(T.caption)
            } else if !state.transcribing {
                Text(tr("按住 \(state.companion.talk.display) 说话", "Hold \(state.companion.talk.display) to talk")).font(T.caption)
            }
            Spacer()
            if state.listening || state.transcribing {
                Button(tr("取消听写", "Cancel dictation")) { state.cancelDictation() }
            }
            if state.localBusy { Button(tr("停止", "Stop")) { state.stop() } }
            if !isStatic && !state.voiceKeptLocal {
                Toggle(tr("实时", "Live"), isOn: Binding(get: { state.live }, set: { state.setLive($0) }))
                    .toggleStyle(.switch).controlSize(.mini)
            }
            if !isStatic {
                Button {
                    let request = state.draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    state.openSearch(SearchIntent.parse(request) ?? SearchIntent(plan: .init(queries: [request])))
                    if state.searchBoard != nil { dismiss() }
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .disabled(!state.canOpenSearch && state.searchBoard == nil)
                .help(tr("公开检索与新建文档", "Public search and new document"))
                .accessibilityLabel(tr("公开检索与新建文档", "Public search and new document"))
            }
            Button(tr("历史", "History"), action: openHistory)
            Button(tr("设置", "Settings"), action: openSettings)
            Button(tr("退出", "Quit")) { NSApp.terminate(nil) }
        }
        .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(OB.ink2)
    }

    func elapsed(_ s: Double) -> String { String(format: "%d:%02d", Int(s) / 60, Int(s) % 60) }

}

extension AppState {
    var modelDisplay: String {
        let name = provider == ChatGPTPlan.providerName ? "ChatGPT" : provider
        if name == "Demo" { return tr("演示模型", "Demo") }
        let modelName = model == "gpt-6.1-terra" ? "GPT-6.1 Terra" : model
        return name + " · " + modelName
    }
}

extension TaskRecord {
    var displayStatus: String {
        switch state {
        case "active": return tr("进行中", "Active")
        case "queued": return tr("排队中", "Queued")
        case "done": return isRehearsal ? tr("未实际执行", "No action") : tr("完成", "Done")
        case "stopped": return tr("已停止", "Stopped")
        default: return state
        }
    }
}
