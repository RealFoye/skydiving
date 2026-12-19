import AppKit
import Combine
import FreefallClient
import FreefallCore

extension AppState {
    var canOpenLanes: Bool {
        searchBoard == nil && laneBoard == nil && !quietSessions && effectiveMode == .background && forcedMode == nil &&
        !listening && !transcribing && !live && !wantsLive && !localBusy && !writeLocked && !hasDraft &&
        !activeDesktopTask && pendingText.isEmpty && pendingCorrection == nil && !insertPending &&
        !recordingShortcut && session?.busy != true && overlay.model.confirm == nil && demo != .running
    }
}

/// Local allocation and the lifetime of one approved group. No singleton
/// connection or task records are shared with the ordinary AppState session.
final class LaneBoard: ObservableObject {
    enum Phase: Equatable { case editing, review, starting, running, ended }
    struct Draft: Equatable {
        var windowID = ""
        var goal = ""
    }

    @Published private(set) var phase: Phase = .editing
    @Published var drafts: [Draft]
    @Published private(set) var windows: [LaneWindow] = []
    @Published private(set) var statuses: [LaneProgress] = []
    @Published private(set) var scanning = false
    @Published private(set) var issue: String?
    @Published private(set) var recipients = ""
    var changed: () -> Void = {}
    private var scan = UUID()
    private var group = UUID()
    private var tap: UserInputTap?
    private var gate: LaneGate?
    private var sessions: [LaneSession] = []
    private var selection: [LaneWindow] = []
    private var reviewed: [Draft] = []
    private var route = ""
    private var timeout: Timer?
    private weak var overlay: BuddyModel?

    init(goals: [String]) {
        drafts = (2...3).contains(goals.count) ? goals.map { Draft(goal: $0) } : [Draft(), Draft()]
    }

    var busy: Bool { phase == .starting || phase == .running }
    var needsReview: Bool { statuses.contains { $0.review != nil } }
    var notice: String {
        if needsReview { return tr("等待逐项确认", "Review actions") }
        switch phase {
        case .editing: return tr("分配窗口", "Assign windows")
        case .review: return tr("核对任务", "Review tasks")
        case .starting: return tr("正在连接", "Connecting")
        case .running:
            let count = statuses.filter { !$0.ended }.count
            return tr("\(count) 路进行中", "\(count) active")
        case .ended: return tr("查看结果", "View results")
        }
    }

    func refresh() {
        guard phase == .editing, !scanning else { return }
        guard AXPermission.trusted else {
            issue = tr("需要 Skydiving 的辅助功能权限。请在系统设置中核对。", "Check Skydiving’s Accessibility permission in System Settings.")
            return
        }
        issue = nil
        scanning = true
        scan = UUID()
        let ticket = scan
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let candidates = LaneWindow.discover()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scan == ticket, self.phase == .editing else { return }
                self.windows = candidates
                for i in self.drafts.indices {
                    let draft = self.drafts[i]
                    if candidates.contains(where: { $0.id == draft.windowID }) { continue }
                    let hits = candidates.filter { draft.goal.localizedCaseInsensitiveContains($0.identity.app) }
                    self.drafts[i].windowID = hits.count == 1 ? hits[0].id : ""
                }
                self.scanning = false
                if candidates.count < 2 {
                    self.issue = tr("请准备两个不同的应用，每个应用只留一个可见的标准窗口，然后刷新。",
                                    "Keep one visible standard window in each of two different apps, then refresh.")
                }
            }
        }
    }

    func addOrRemoveThird() {
        guard phase == .editing else { return }
        if drafts.count == 2 { drafts.append(Draft()) }
        else if drafts.count == 3 { drafts.removeLast() }
    }

    func window(at index: Int) -> LaneWindow? {
        guard drafts.indices.contains(index) else { return nil }
        return windows.first { $0.id == drafts[index].windowID }
    }

    var goals: [String] { drafts.map { $0.goal.trimmingCharacters(in: .whitespacesAndNewlines) } }
    var valid: Bool {
        !scanning && LanePlan.valid(windows: drafts.indices.compactMap { window(at: $0)?.identity }, goals: goals)
    }

    func review(state: AppState) {
        guard state.laneBoard === self, phase == .editing, valid else { return }
        guard state.disclosureAccepted else { state.showDisclosure(); return }
        guard state.effectiveMode == .background, !state.quietSessions else {
            issue = tr("请先选择后台模式和非演示模型。", "Select Background and a non-demo model first.")
            return
        }
        selection = drafts.indices.compactMap { window(at: $0) }
        reviewed = drafts
        route = state.brainURL + "|" + state.providerSpec
        recipients = state.shownRecipients.joined(separator: " · ")
        issue = nil
        phase = .review
        changed()
    }

    func edit() {
        guard phase == .review else { return }
        phase = .editing
        reviewed = []
        issue = nil
        changed()
    }

    private func authorised(_ state: AppState) -> Bool {
        state.laneBoard === self && state.session == nil && state.effectiveMode == .background &&
        !state.localBusy && !state.listening && !state.transcribing && !state.live && !state.quietSessions &&
        state.disclosureAccepted && route == state.brainURL + "|" + state.providerSpec &&
        state.shownRecipients.joined(separator: " · ") == recipients && reviewed == drafts && valid
    }

    func start(state: AppState) {
        guard phase == .review else { return }
        guard authorised(state), let url = BrainLaunch.sessionURL(state.brainURL), AXPermission.trusted else {
            edit()
            issue = tr("共享范围、权限或连接已变化，请重新核对。", "Sharing, permissions or connection changed. Review the assignments again.")
            return
        }
        let id = UUID()
        group = id
        let gate = LaneGate(ids: selection.indices.map { String($0 + 1) })
        self.gate = gate
        let tap = UserInputTap(clock: SessionClock())
        tap.onDecision = { [weak self] decision, _ in
            guard decision == .killAll else { return }
            gate.stopAll()  // synchronous, before any panel or socket work
            self?.stopAll()
        }
        guard tap.start() else {
            gate.stopAll()
            issue = tr("无法监听紧急停止键，未开始任务。请检查辅助功能或输入监控权限。",
                       "The emergency stop shortcut is unavailable. Check Accessibility or Input Monitoring.")
            return
        }
        self.tap = tap
        overlay = state.overlay.model
        statuses = selection.map { _ in LaneProgress() }
        sessions = selection.enumerated().compactMap { index, window in
            guard let lane = LaneIdentity(number: index + 1, group: id, window: window.identity),
                  let session = LaneSession(lane: lane, window: window, goal: goals[index], url: url,
                                            gate: gate, countdown: state.countdown,
                                            fullAuthority: state.fullAuthority) else { return nil }
            session.onProgress = { [weak self] status in
                guard let self, self.group == id, self.statuses.indices.contains(index) else { return }
                self.statuses[index] = status
                if status.ended { self.overlay?.hideLane(lane.id, fade: status.stage == .done) }
                if self.statuses.allSatisfy(\.ended) { self.endGroup() }
                self.changed()
            }
            session.onCursor = { [weak self] point in
                guard let self, self.group == id else { return }
                if let point, gate.ticket(lane.id) != nil { self.overlay?.moveLane(lane, to: point) }
                else { self.overlay?.hideLane(lane.id) }
            }
            return session
        }
        phase = .starting
        changed()
        guard sessions.count == selection.count else {
            issue = tr("窗口分配无效，请重新选择。", "The window assignments are invalid. Select them again.")
            stopAll()
            return
        }
        let open: () -> Void = { [weak self, weak state] in
            guard let self, let state, self.group == id, self.phase == .starting else { return }
            guard self.authorised(state) else { self.stopAll(); return }
            self.timeout?.invalidate()
            self.timeout = nil
            self.phase = .running
            self.changed()
            for session in self.sessions { session.start() }
        }
        if state.autoStartBrain, BrainLaunch.localEndpoint(url.absoluteString) != nil {
            timeout = Timer.scheduledTimer(withTimeInterval: 40, repeats: false) { [weak self] _ in
                guard let self, self.group == id, self.phase == .starting else { return }
                self.issue = tr("启动服务超时，未提交任务。", "Service startup timed out. No tasks were submitted.")
                self.stopAll()
            }
            state.ensureBrain(url.absoluteString) { [weak self] outcome in
                guard let self, self.group == id, self.phase == .starting else { return }
                if case .failed = outcome {
                    self.issue = tr("模型服务未能启动。", "Could not start the model service.")
                    self.stopAll()
                } else { open() }
            }
        } else { open() }
    }

    func togglePause(_ index: Int) {
        if phase == .running, sessions.indices.contains(index) { sessions[index].togglePause() }
    }

    func stop(_ index: Int) {
        if phase == .running, sessions.indices.contains(index) { sessions[index].stop() }
    }

    func answer(_ index: Int, id: String, allow: Bool) {
        if phase == .running, sessions.indices.contains(index) { sessions[index].answer(id: id, approved: allow) }
    }

    func stopAll() {
        gate?.stopAll()
        overlay?.clearLanes()
        guard busy else { return }
        for session in sessions { session.stop() }
        endGroup()
        changed()
    }

    private func endGroup() {
        gate?.stopAll()
        timeout?.invalidate()
        timeout = nil
        tap?.stop()
        tap = nil
        sessions = []
        phase = .ended
    }
}
