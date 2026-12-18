import AppKit
import FreefallClient
import FreefallCore
import SwiftUI

private final class LanePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var dismiss: () -> Void = {}
    override func cancelOperation(_ sender: Any?) { dismiss() }
}

extension AppDelegate {
    func showLanePanel() {
        guard let board = state.laneBoard else { return }
        commandPanel?.orderOut(nil)
        if let panel = lanePanel { panel.orderFrontRegardless(); return }
        let visible = (floatingBar?.screen ?? NSScreen.main)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 900, height: 680)
        let size = CGSize(width: min(624, visible.width - 24), height: min(544, visible.height - 24))
        let frame = CGRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2,
                           width: size.width, height: size.height)
        let panel = LanePanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        panel.dismiss = { [weak self, weak board] in
            guard let self, let board, self.state.laneBoard === board else { return }
            self.lanePanel?.orderOut(nil)
            guard !board.busy else { return }
            board.stopAll()
            self.lanePanel = nil
            self.state.laneBoard = nil
            self.refreshIndicator()
            self.state.connect()
        }
        panel.contentView = NSHostingView(rootView: LanePanelView(state: state, board: board, dismiss: panel.dismiss)
            .frame(width: size.width, height: size.height))
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.isOpaque = false
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isRestorable = false
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.setAccessibilityLabel(tr("Skydiving 并行任务", "Skydiving parallel tasks"))
        lanePanel = panel
        panel.orderFrontRegardless()
        board.refresh()
        refreshIndicator()
    }
}

struct LanePanelView: View {
    @ObservedObject var state: AppState
    @ObservedObject var board: LaneBoard
    @ObservedObject private var language = LanguageStore.shared
    var dismiss: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            OBRule()
            if let issue = board.issue {
                Text(issue).font(T.callout).foregroundStyle(OB.danger).fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if board.phase == .editing {
                        Text(tr("为每个应用选择一个窗口。各项任务独立执行，无法相互传递内容。",
                                "Choose one window per app. Each task runs independently and cannot pass data to another."))
                            .font(T.body).fixedSize(horizontal: false, vertical: true)
                        ForEach(board.drafts.indices, id: \.self) { index in allocation(index) }
                        HStack {
                            Button(board.drafts.count == 2 ? tr("＋ 添加第三项", "+ Add a third task") : tr("移除第三项", "Remove third task")) {
                                board.addOrRemoveThird()
                            }.buttonStyle(LinkButton())
                            Spacer()
                            if board.scanning { ProgressView().controlSize(.small) }
                            Button(tr("刷新窗口", "Refresh windows")) { board.refresh() }
                                .buttonStyle(LinkButton()).disabled(board.scanning)
                        }
                        Text(tr("仅列出只有一个标准窗口的应用。请选择不同窗口，每项填写一条不同的完整指令。",
                                "Only apps with a single standard window are listed. Choose distinct windows and enter a separate request for each."))
                            .font(T.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
                    } else {
                        if board.phase == .review { disclosure }
                        ForEach(board.drafts.indices, id: \.self) { index in card(index) }
                    }
                }
                .padding(.trailing, 3)
            }
            OBRule()
            footer
        }
        .padding(18)
        .foregroundStyle(OB.ink)
        .background(OB.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(OB.lineStrong))
        .id(language.drawn)
        .onExitCommand(perform: dismiss)
    }

    private var header: some View {
        HStack(spacing: 10) {
            OBChute(size: 24)
            Text(tr("并行任务", "Parallel tasks")).font(OB.serif(22))
            Text(board.notice).font(T.callout).foregroundStyle(OB.ink2)
            Spacer()
            Button(board.busy ? tr("收起", "Hide") : tr("关闭", "Close"), action: dismiss)
                .buttonStyle(LinkButton())
        }
    }

    private var disclosure: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(state.modelDisplay + (board.recipients.isEmpty ? "" : " · " + board.recipients))
                .font(T.headline).textSelection(.enabled)
            if let url = BrainLaunch.sessionURL(state.brainURL), let host = url.host,
               BrainLaunch.localEndpoint(url.absoluteString) == nil {
                Text(verbatim: tr("连接到外部服务 \(host)，实际模型由服务端决定。",
                                  "Using the external service at \(host). It selects the actual model."))
                    .foregroundStyle(OB.danger)
            }
            if state.captureMode == .app {
                Text(tr("并行期间临时改用以下窗口，结束后保留原来的单应用设置。",
                        "These windows temporarily replace your single-app selection. Your saved setting will stay unchanged."))
                    .foregroundStyle(OB.ink2)
            }
            Text(tr("仅本次授权下列窗口。模型和安全检查可能收到各自的指令、控件名称及位置，可能产生多份费用。并行任务不共享屏幕图像或输入框内容，不写入历史或记忆。",
                    "Only the listed windows are authorised for this run. Model and safety providers may receive each request, control names and positions. Multiple requests may incur charges. No screenshots, field values, history or memory."))
            Text(tr("只允许后台按下控件和填写空白输入框。每次操作单独核对，超时自动停止。",
                    "Only background control presses and filling empty fields are allowed. Each action requires approval and expires automatically."))
        }
        .font(T.callout).fixedSize(horizontal: false, vertical: true)
    }

    private func number(_ index: Int) -> some View {
        Text("\(index + 1)").font(OB.mono(13, .bold))
            .foregroundStyle(.white).frame(width: 24, height: 24)
            .background(Color(nsColor: NSColor(hex: LanePlan.colours[index])), in: Circle())
    }

    private func windowName(_ window: LaneWindow) -> String {
        let name = window.identity.title.isEmpty ? tr("无标题窗口", "Untitled window") : window.identity.title
        return window.identity.app + " · " + name
    }

    private func allocation(_ index: Int) -> some View {
        HStack(alignment: .top, spacing: 12) {
            number(index)
            VStack(alignment: .leading, spacing: 7) {
                Picker(tr("窗口", "Window"), selection: $board.drafts[index].windowID) {
                    Text(tr("选择窗口", "Select a window")).tag("")
                    ForEach(board.windows) { window in
                        Text(verbatim: windowName(window)).tag(window.id)
                    }
                }.disabled(board.scanning)
                    .accessibilityLabel(tr("任务 \(index + 1) 的窗口", "Window for task \(index + 1)"))
                TextField(tr("只在这个窗口完成什么？", "What should happen in this window?"),
                          text: $board.drafts[index].goal, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(1...4)
                    .accessibilityLabel(tr("任务 \(index + 1) 的指令", "Request for task \(index + 1)"))
                if !board.drafts[index].goal.isEmpty && !LanePlan.validGoal(board.drafts[index].goal) {
                    Text(tr("请写一项独立任务，去掉跨窗口传值和特殊字符，最多 1800 字。",
                            "Use an independent request of up to 1,800 characters without transfers or control characters."))
                        .font(T.caption).foregroundStyle(OB.danger)
                }
            }
        }
        .padding(12).background(OB.card, in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private func card(_ index: Int) -> some View {
        if let window = board.window(at: index) {
            let status = board.statuses.indices.contains(index) ? board.statuses[index] : nil
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 9) {
                    number(index)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: windowName(window)).font(T.headline).fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: board.goals[index]).font(T.body).foregroundStyle(OB.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if let status { controls(index, status: status) }
                }
                if let review = status?.review { approval(index, review: review) }
                if let reason = status?.reason {
                    Text(reason).font(T.callout).foregroundStyle(OB.danger).fixedSize(horizontal: false, vertical: true)
                }
                if let reply = status?.reply {
                    Text(verbatim: reply).font(T.body).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .background(OB.card, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(status?.review == nil ? OB.line : OB.danger))
        }
    }

    private func controls(_ index: Int, status: LaneProgress) -> some View {
        VStack(alignment: .trailing, spacing: 6) {
            Text(status.caption).font(T.label).foregroundStyle(status.stage == .failed ? OB.danger : OB.ink)
            if !status.ended, board.phase == .running {
                HStack(spacing: 10) {
                    if status.stage == .running || status.stage == .paused {
                        Button(status.stage == .paused ? tr("继续", "Resume") : tr("暂停", "Pause")) { board.togglePause(index) }
                    }
                    Button(tr("停止", "Stop")) { board.stop(index) }
                        .accessibilityLabel(tr("停止任务 \(index + 1)", "Stop task \(index + 1)"))
                }.buttonStyle(LinkButton())
            }
        }
        .fixedSize()
    }

    private func approval(_ index: Int, review: LaneProgress.Review) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            OBRule()
            Text(tr("请核对控件", "Check the control") + " · " + review.control).font(T.headline)
            if let window = board.window(at: index) {
                Text(verbatim: "#\(index + 1) · " + windowName(window))
                    .font(T.label).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
            }
            Text(verbatim: review.operation).font(T.body).fixedSize(horizontal: false, vertical: true)
            if let detail = review.detail, !detail.isEmpty {
                Text(verbatim: detail).font(T.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                TimelineView(.periodic(from: .now, by: 0.25)) { context in
                    let seconds = Int(max(0, ceil(review.expires.timeIntervalSince(context.date))))
                    Text(tr("\(seconds) 秒后取消", "Cancels in \(seconds) s")).font(T.mono).foregroundStyle(OB.danger)
                }
                Spacer()
                Button(tr("拒绝并停止", "Deny and stop")) { board.answer(index, id: review.id, allow: false) }
                    .buttonStyle(LinkButton())
                Button(tr("仅批准第 \(index + 1) 项这一步", "Approve one step for #\(index + 1)")) {
                    board.answer(index, id: review.id, allow: true)
                }.buttonStyle(OBSecondaryButton())
            }
        }.id(review.id)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if board.phase == .editing {
                Text(tr("后台 · 不移动鼠标或键盘", "Background · No mouse or keyboard input"))
                    .font(T.callout).foregroundStyle(OB.ink2)
                Spacer()
                Button(tr("核对分配", "Review assignments")) { board.review(state: state) }
                    .buttonStyle(PrimaryButton()).disabled(!board.valid)
            } else if board.phase == .review {
                Button(tr("返回修改", "Edit assignments")) { board.edit() }.buttonStyle(LinkButton())
                Spacer()
                Button(tr("授权并开始 \(board.drafts.count) 项任务", "Authorise and start \(board.drafts.count) tasks")) {
                    board.start(state: state)
                }.buttonStyle(PrimaryButton())
            } else {
                Text(tr("连按两次 Esc 全部停止。已提交的操作无法撤销。",
                        "Press Esc twice to stop all. Submitted actions cannot be undone."))
                    .font(T.callout).foregroundStyle(OB.ink2)
                Spacer()
                if board.busy {
                    Button(tr("全部停止", "Stop all")) { board.stopAll() }.buttonStyle(OBSecondaryButton())
                } else {
                    Button(tr("完成", "Done"), action: dismiss).buttonStyle(PrimaryButton())
                }
            }
        }
    }
}

private extension LaneProgress {
    var caption: String {
        switch stage {
        case .connecting: return tr("连接中", "Connecting")
        case .running: return tr("进行中 · \(actions) 步", "Active · \(actions) steps")
        case .paused: return tr("已暂停", "Paused")
        case .checking: return tr("核对中", "Checking")
        case .confirming: return tr("等待确认", "Review")
        case .applying: return tr("执行中", "Applying")
        case .done: return tr("已完成", "Done")
        case .stopped: return tr("已停止", "Stopped")
        case .failed: return tr("需检查", "Check target")
        }
    }
}
