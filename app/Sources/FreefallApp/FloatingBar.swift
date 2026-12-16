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
    var busy: Bool { state.localBusy || state.menuBarActivity.isActive || TaskBook.activeIndex(session: state.brainSession, in: state.tasks) != nil || state.transcribing || state.listening }

    var hasDetails: Bool { !busy && (state.hasDraft || state.floatingNotice != nil) }

    func openStatus(review: () -> Void) {
        if hasDetails { review() } else { expand() }
    }

    var title: String {
        guard hasDetails else { return "Skydiving" }
        if state.chatDraft != nil {
            return state.localFeedback == nil ? tr("微信 · 未发送", "WeChat · Unsent") : tr("微信 · 请检查", "Check WeChat")
        }
        if let doc = state.documentDraft {
            if state.localFeedback != nil { return tr("操作未完成", "Not completed") }
            return doc.kind == .notesDrawing ? tr("暂不支持画笔", "Pen unavailable") : tr("Word · 待确认", "Review Word")
        }
        switch state.floatingNotice {
        case .failure: return tr("操作未完成", "Not completed")
        case .reply: return tr("收到回复", "New reply")
        case .success, .completed, nil: return "Skydiving"
        }
    }

    var status: String {
        if state.listening { return state.talkTrigger == .button ? tr("再点麦克风发送", "Tap mic to send") : tr("松开发送", "Release to send") }
        if state.transcribing { return tr("正在识别", "Transcribing") }
        if state.localBusy { return tr("正在处理", "Working") }
        if state.menuBarActivity.isActive { return state.menuBarActivity.displayLabel.word }
        if busy { return tr("正在处理", "Working") }
        if state.hasDraft {
            if state.localFeedback != nil { return tr("查看原因和草稿 ›", "Review issue ›") }
            if state.chatDraft != nil { return tr("核对对象和草稿 ›", "Review draft ›") }
            if state.documentDraft?.kind == .notesDrawing { return tr("可插入小猪图片 ›", "Preview picture ›") }
            return tr("查看草稿 ›", "Review draft ›")
        }
        switch state.floatingNotice {
        case .failure: return tr("查看原因 ›", "View details ›")
        case .reply: return tr("查看回复 ›", "Read reply ›")
        case .success(let text), .completed(let text): return text
        case nil: break
        }
        if state.effectiveMode == .dryRun { return tr("演练 · 不执行", "Preview only") }
        return state.effectiveMode.title + (state.confirmRisky ? "" : tr(" · 免确认", " · Auto"))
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
            .help(hasDetails ? status : tr("展开输入框", "Open command box"))
            .popover(isPresented: $reviewing, arrowEdge: .bottom) {
                FloatingDetail(state: state) { reviewing = false }
            }
            .onChange(of: hasDetails) { _, available in if !available { reviewing = false } }
            Button(action: expand) {
                Image(systemName: "keyboard").frame(width: 26, height: 32)
            }.accessibilityLabel(tr("键盘输入", "Type a request"))
            if busy {
                Button { state.stop() } label: {
                    Image(systemName: "stop.fill").font(.system(size: 11)).foregroundStyle(.white)
                        .frame(width: 28, height: 28).background(Color.red.opacity(0.85), in: Circle())
                }.accessibilityLabel(tr("停止", "Stop"))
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
            .disabled(state.live || state.transcribing || state.localBusy || state.recordingShortcut)
            .accessibilityLabel(state.listening ? tr("结束听写并发送", "Finish and send") : tr("点击说话", "Click to talk"))
        }
        .buttonStyle(.plain).foregroundStyle(.white).font(.system(size: 16))
        .frame(width: Self.size.width, height: Self.size.height)
        .background(Color(nsColor: NSColor(hex: 0x17191F)), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.2)))
        .contextMenu {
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
                Text(state.hasDraft ? tr("查看草稿", "Review draft") : tr("任务详情", "Task details"))
                    .font(T.headline)
                Spacer()
                Button(action: close) { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).accessibilityLabel(tr("收起", "Close"))
            }
            if state.hasDraft {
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
            p.setFrameOrigin(CommandBox.barOrigin(size: size, visibleFrame: screen.visibleFrame))
        }
        p.setFrameAutosaveName("SkydivingFloatingBar")
        p.orderFrontRegardless()
        floatingBar = p
    }
}
