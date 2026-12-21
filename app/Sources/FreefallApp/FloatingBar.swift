import AppKit
import FreefallClient
import FreefallCore
import SwiftUI

/// Raw replies, names and message bodies are only shown on request.
enum FloatingNotice: Equatable {
    case failure(String), success(String), reply(String), completed(String)

    var text: String {
        switch self {
        case .failure(let s), .success(let s), .reply(let s), .completed(let s): return s
        }
    }
}

/// No incoming task or result can present a panel. Only a click on the
/// status opens its small detail view. The keyboard opens the command box.
struct FloatingBar: View {
    @ObservedObject var state: AppState
    @ObservedObject private var language = LanguageStore.shared
    @Environment(\.onboardingStatic) private var sample
    @ViewState private var reviewing = false
    var expand: () -> Void = {}
    var settings: () -> Void = {}
    var hide: () -> Void = {}
    static let size = CGSize(width: 304, height: 58)
    var busy: Bool { state.searchBoard?.busy == true || state.laneBoard?.busy == true || state.localBusy || state.insertPending || state.session?.providingGuidance == true || state.menuBarActivity.isActive || TaskBook.activeIndex(session: state.brainSession, in: state.tasks) != nil || state.transcribing || state.listening }

    var hasDetails: Bool { state.searchBoard == nil && state.laneBoard == nil && !busy && (state.pendingCorrection != nil || state.hasDraft || state.floatingNotice != nil) }

    func openStatus(review: () -> Void) {
        if hasDetails { review() } else { expand() }
    }

    private var expandTitle: String {
        if state.question != nil { return tr("查看并回答问题", "Review and answer") }
        if state.searchBoard != nil { return tr("展开公开检索", "Show public search") }
        if state.laneBoard != nil { return tr("展开并行任务", "Show parallel tasks") }
        return tr("键盘输入", "Type a request")
    }

    var title: String {
        if state.question != nil { return tr("等你回答", "Your input needed") }
        if state.searchBoard != nil { return tr("公开检索", "Public search") }
        if state.laneBoard != nil { return tr("并行任务", "Parallel tasks") }
        guard hasDetails else { return "Skydiving" }
        if state.pendingCorrection != nil && state.steeringReview != nil { return tr("改口待核对", "Review correction") }
        if state.pendingCorrection != nil { return tr("新指令待核对", "Review request") }
        if state.writeLocked { return tr("请核对结果", "Check result") }
        if let chat = state.chatDraft, state.requiresNameChoice { return chat.channel.title + tr(" · 选择名称", " · Choose") }
        if let chat = state.chatDraft {
            return chat.channel.title + (state.localFeedback == nil ? tr(" · 未发送", " · Unsent") : tr(" · 请检查", " · Check"))
        }
        if let doc = state.documentDraft {
            if state.localFeedback != nil { return tr("操作未完成", "Not completed") }
            if doc.kind == .notesDrawing {
                return state.effectiveMode == .background ? tr("后台暂不支持画笔", "Use Take over")
                    : tr("小猪图片", "Pig picture")
            }
            if doc.kind == .newText { return tr("文本编辑 · 待确认", "Review text") }
            return tr("Word · 待确认", "Review Word")
        }
        switch state.floatingNotice {
        case .failure: return tr("操作未完成", "Not completed")
        case .reply: return tr("收到回复", "New reply")
        case .success, .completed, nil: return "Skydiving"
        }
    }

    var status: String {
        if state.question != nil { return tr("已暂停 · 查看问题 ›", "Paused · Answer ›") }
        if let search = state.searchBoard { return search.notice + " ›" }
        if let board = state.laneBoard { return board.notice + " ›" }
        if state.listening { return state.talkTrigger == .button ? tr("再点麦克风结束", "Tap mic to finish") : state.releaseLabel }
        if state.transcriptIsFinal { return state.transcriptAwaitsReview ? tr("请核对语音", "Review dictation") : tr("即将发送", "Sending") }
        if state.transcribing { return tr("正在识别", "Transcribing") }
        if state.insertPending { return tr("正在插入", "Inserting") }
        if state.localBusy && state.writingReview != nil { return tr("正在起草正文", "Drafting text") }
        if state.localBusy { return tr("正在处理", "Working") }
        if state.session?.providingGuidance == true { return tr("本次仅指引", "Instructions only") }
        if let phase = state.workflowStatus, busy { return phase }
        if state.menuBarActivity.isActive { return state.menuBarActivity.displayLabel.word }
        if busy { return tr("正在处理", "Working") }
        if state.pendingCorrection != nil, let review = state.steeringReview {
            return tr("核对改口 · 剩余 \(review.seconds) 秒 ›", "Review · \(review.seconds)s left ›")
        }
        if state.pendingCorrection != nil { return tr("编辑或丢弃 ›", "Edit or discard ›") }
        if state.hasDraft {
            if state.writeLocked { return tr("已暂停 · 防止重复 ›", "Check before retry ›") }
            if state.requiresNameChoice { return tr("发现相似名称 ›", "Similar names ›") }
            if state.localFeedback != nil { return tr("查看原因和草稿 ›", "Review issue ›") }
            if state.chatDraft != nil { return state.deliveryRequested ? tr("核对并发送 ›", "Review & send ›") : tr("核对对象和草稿 ›", "Review draft ›") }
            if state.documentDraft?.kind == .notesDrawing { return tr("接管可画 · 小猪图片 ›", "Preview picture ›") }
            return tr("查看草稿 ›", "Review draft ›")
        }
        switch state.floatingNotice {
        case .failure: return tr("查看原因 ›", "View details ›")
        case .reply: return tr("查看回复 ›", "Read reply ›")
        case .success(let text), .completed(let text): return text
        case nil: break
        }
        if state.effectiveMode == .dryRun { return tr("演练 · 不执行", "Preview only") }
        return state.effectiveMode.title + (state.confirmRisky ? "" : tr(" · 减少询问", " · Fewer prompts"))
    }

    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                VStack(spacing: 3) {
                    ForEach(0..<3, id: \.self) { _ in
                        HStack(spacing: 3) {
                            Circle().frame(width: 3, height: 3)
                            Circle().frame(width: 3, height: 3)
                        }
                    }
                }.foregroundStyle(.white.opacity(0.46))
                if !sample { WindowHandle() }
            }.frame(width: 18, height: 38).help(tr("拖动悬浮窗", "Drag floating bar"))
            Button {
                openStatus { reviewing.toggle() }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Circle().fill(!state.confirmRisky ? Color(red: 1, green: 0.54, blue: 0.45) : Color(red: 0.48, green: 0.7, blue: 1)).frame(width: 6, height: 6)
                        Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.85)
                    }
                    Text(status).font(.system(size: 11.5)).foregroundStyle(.white.opacity(0.82)).lineLimit(1)
                }.frame(width: 118, alignment: .leading).contentShape(Rectangle())
            }
            .accessibilityLabel(title + " " + status)
            .help(hasDetails ? status : expandTitle)
            .popover(isPresented: $reviewing, arrowEdge: .bottom) {
                FloatingDetail(state: state) { reviewing = false }
            }
            .onChange(of: hasDetails) { _, available in if !available { reviewing = false } }
            Button(action: expand) {
                Image(systemName: state.searchBoard != nil ? "magnifyingglass" : (state.laneBoard != nil ? "square.grid.2x2" : "keyboard")).frame(width: 26, height: 32)
            }.accessibilityLabel(expandTitle)
            if busy {
                Button { state.stop() } label: {
                    Image(systemName: "stop.fill").font(.system(size: 11)).foregroundStyle(.white)
                        .frame(width: 28, height: 28).background(Color.red.opacity(0.85), in: Circle())
                }
                .accessibilityLabel(state.laneBoard != nil ? tr("全部停止", "Stop all") : tr("停止", "Stop"))
                .help(state.laneBoard != nil ? tr("全部停止", "Stop all") : tr("停止", "Stop"))
            } else {
                Button(action: settings) {
                    Image(systemName: "gearshape").frame(width: 26, height: 32)
                }.accessibilityLabel(tr("设置", "Settings"))
            }
            Button {
                if state.listening { state.stopListening(from: .button) } else { state.startListening(from: .button) }
            } label: {
                Group {
                    if state.listening { RecordingMeter(model: state.overlay.model) }
                    else { Image(systemName: "mic.fill").font(.system(size: 17, weight: .semibold)) }
                }
                    .frame(width: 40, height: 40)
                    .background(state.listening ? Color(red: 0.72, green: 0.16, blue: 0.12) : Color(red: 0.14, green: 0.36, blue: 0.94), in: Circle())
            }
            .disabled(state.searchBoard != nil || state.laneBoard != nil || state.live || state.transcribing || state.localBusy || state.writeLocked || state.recordingShortcut)
            .accessibilityLabel(state.listening ? tr("结束听写并核对", "Finish and review") : tr("点击说话", "Click to talk"))
        }
        .buttonStyle(.plain).foregroundStyle(.white).font(.system(size: 16))
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Color(nsColor: NSColor(hex: 0x17191F)), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.2)))
        .contextMenu {
            if let version = BrainLaunch.localRevision() {
                Text(tr("Skydiving 本地版 \(version)", "Skydiving local \(version)"))
                Divider()
            }
            Button(tr("公开检索…", "Public search…")) { state.openSearch() }
                .disabled(!state.canOpenSearch && state.searchBoard == nil)
            Button(tr("并行任务…", "Parallel tasks…")) { state.openLanes() }
                .disabled(!state.canOpenLanes && state.laneBoard == nil)
            Button(tr("设置", "Settings"), action: settings)
            Button(tr("隐藏悬浮窗", "Hide floating bar"), action: hide)
            Button(tr("退出 Skydiving", "Quit Skydiving")) { NSApp.terminate(nil) }
        }
        .id(language.drawn)
    }
}

/// Only the microphone meter observes the 60 Hz model while recording.
private struct RecordingMeter: View {
    @ObservedObject var model: BuddyModel
    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<5, id: \.self) { i in
                let weight = Double(3 - abs(2 - i)) / 3
                Capsule().frame(width: 2.5, height: 3 + weight * (8 + 14 * model.micLevel))
            }
        }.accessibilityHidden(true)
    }
}

struct FloatingDetail: View {
    @ObservedObject var state: AppState
    var close: () -> Void = {}
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(state.hasDraft
                     ? (state.deliveryRequested ? tr("核对后发送", "Review before sending") : tr("查看草稿", "Review draft"))
                     : tr("任务详情", "Task details"))
                    .font(T.headline)
                Spacer()
                Button(action: close) { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel(tr("收起", "Close"))
            }
            if state.speechRetry {
                Button(tr("重新听写", "Try dictation again")) {
                    close()
                    state.startListening(from: .button)
                }.buttonStyle(OBSecondaryButton())
            }
            if state.pendingCorrection != nil {
                CorrectionEditor(state: state, close: close)
            } else if state.hasDraft {
                if let note = state.localFeedback {
                    Text(note).font(T.callout).fixedSize(horizontal: false, vertical: true)
                }
                DraftEditor(state: state)
            } else if let notice = state.floatingNotice {
                ViewThatFits(in: .vertical) {
                    Text(notice.text).fixedSize(horizontal: false, vertical: true)
                    ScrollView { Text(notice.text).frame(maxWidth: .infinity, alignment: .leading) }
                }
                .font(T.body).textSelection(.enabled).frame(maxHeight: 240).fixedSize(horizontal: false, vertical: true)
                Button(tr("知道了", "Dismiss")) {
                    state.floatingNotice = nil
                    close()
                }.buttonStyle(LinkButton())
            }
            if let file = state.lastDocument {
                Button(tr("在访达中显示文件", "Reveal file in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                }.buttonStyle(LinkButton())
            }
            if state.hasDraft || state.localFeedback != nil {
                HStack {
                    if let ms = state.recognitionElapsedMS {
                        Text(tr("听写 \(ms) 毫秒", "Speech \(ms) ms"))
                    }
                    if let ms = state.writeReadyMS {
                        Text(tr("写入前 \(ms) 毫秒", "Before write \(ms) ms"))
                    }
                    if let ms = state.localElapsedMS {
                        Text(tr("操作共 \(ms) 毫秒", "Action total \(ms) ms"))
                    }
                }.font(T.caption).foregroundStyle(OB.ink2)
            }
        }
        .foregroundStyle(OB.ink).padding(14).frame(width: 414).background(OB.surface)
        .onExitCommand(perform: close)
    }
}

private struct WindowHandle: NSViewRepresentable {
    final class Handle: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) {}
}

extension AppDelegate {
    func refreshBar() {
        guard state.onboarded, state.showFloatingBar else {
            floatingBar?.orderOut(nil)
            return
        }
        if let p = floatingBar { p.orderFrontRegardless(); return }
        let size = FloatingBar.size
        let p = NSPanel(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.contentView = NSHostingView(rootView: FloatingBar(
            state: state, expand: { [weak self] in self?.openCommandBox() },
            settings: { [weak self] in self?.show("settings") },
            hide: { [weak self] in self?.state.showFloatingBar = false }))
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.sharingType = .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        if let screen = NSScreen.main {
            let work = screen.visibleFrame
            var point = CommandBox.barOrigin(size: size, visibleFrame: work)
            point.y = max(point.y, min(work.minY + 122, work.maxY - size.height))
            p.setFrameOrigin(point)
        }
        p.setFrameAutosaveName("SkydivingFloatingBar")
        p.orderFrontRegardless()
        floatingBar = p
        NotificationCenter.default.addObserver(self, selector: #selector(barMoved(_:)),
                                               name: NSWindow.didMoveNotification, object: p)
        NotificationCenter.default.addObserver(self, selector: #selector(barMoved(_:)),
                                               name: NSWindow.didChangeScreenNotification, object: p)
    }
}
