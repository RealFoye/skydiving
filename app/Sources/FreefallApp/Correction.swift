import Foundation
import FreefallClient
import FreefallCore
import SwiftUI

extension AppState {
    func observeSteering(_ s: ClientSession) {
        s.events.steeringChanged = { [weak self, weak s] review in
            guard let self, let s, self.session === s else { return }
            if review == nil, self.steeringReview != nil { self.heldCorrection = self.pendingCorrection }
            self.steeringReview = review
        }
        s.events.steeringStarted = { [weak self, weak s] in
            guard let self, let s, self.session === s else { return }
            self.pendingCorrection = nil
            self.heldCorrection = nil
            self.workflowStatus = nil
            self.awaitingTaskStart = true
        }
    }

    var activeDesktopTask: Bool {
        awaitingTaskStart || insertPending || session?.providingGuidance == true || TaskBook.activeIndex(session: brainSession, in: tasks) != nil ||
        (status == .connected && (label == .thinking || label == .working || session?.busy == true))
    }

    static func explicitCorrection(_ text: String) -> Bool {
        TaskSteering.fragment(text) || text.range(of: #"^(?:等等|等一下|不对|先停|停一下|wait\b|instead\b|correction\b)"#,
                                                  options: [.regularExpression, .caseInsensitive]) != nil
    }

    var sameCorrectionSession: Bool {
        guard let session, let id = session.sessionID, !id.isEmpty, id == brainSession,
              status == .connected, disclosureAccepted, forcedMode == nil,
              effectiveMode == .background, session.config.mode == .background, captureMode == .app,
              session.config.captureMode == .app, let sharedApp, session.config.targetApp == sharedApp,
              !live, laneBoard == nil, searchBoard == nil else { return false }
        return true
    }

    /// A key-down and a typed interruption share the same stop path. Never
    /// call ask(), queue text or interpret a transcript on this path.
    func beginCorrection(clip: UUID? = nil, allowSteering: Bool = true) {
        let prefix = TaskBook.run(session: brainSession, task: "")
        let active = tasks.filter { $0.state == "active" && $0.run?.hasPrefix(prefix) == true }
        let allow = allowSteering && sameCorrectionSession && !awaitingTaskStart && pendingText.isEmpty &&
            pendingCorrection == nil && active.count == 1 &&
            session?.steeringTaskID.map { prefix + $0 } == active.first?.run
        awaitingTaskStart = false
        pendingText.removeAll()
        workflowStatus = nil
        if let clip { session?.interruptForDictation(clip, allowSteering: allow) }
        else { session?.interruptForCorrection(allowSteering: allow) }
        steeringReview = session?.steeringReview
        overlay.model.hideCursor()
    }

    func holdCorrection(_ text: String, alreadyStopped: Bool = false) {
        guard !writeLocked, !localBusy else { return }
        let teaching = wantsGuidance(text)
        if !alreadyStopped && pendingCorrection == nil { beginCorrection(allowSteering: !teaching) }
        if let review = steeringReview, [.awaitingFrame, .awaitingStart].contains(review.phase) { return }
        if teaching {
            session?.cancelSteering()
            steeringReview = nil
        }
        discardDraft()
        speechRetry = false
        floatingNotice = nil
        lastDocument = nil
        pendingCorrection = text
        heldCorrection = text
        voiceFeedback = nil
        workflowStatus = nil
        let hint = teaching ? tr("请核对指引请求", "Review request for instructions")
            : steeringReview != nil ? tr("请核对改口", "Review correction") : tr("请核对新指令", "Review new request")
        overlay.model.set(state: .paused, text: hint)
    }

    func discardCorrection() {
        session?.cancelSteering()
        steeringReview = nil
        heldCorrection = nil
        pendingCorrection = nil
    }

    func rewriteCorrection() {
        if let text = pendingCorrection, !text.isEmpty { heldCorrection = text }
        session?.cancelSteering()
        steeringReview = nil
        pendingCorrection = ""
    }

    /// A failed or unsupported handoff cannot silently turn the original
    /// fragment into an independent request, even if a new socket is open.
    var needsCorrectionRewrite: Bool {
        guard steeringReview == nil, let heldCorrection, let text = pendingCorrection, !wantsGuidance(text) else { return false }
        return text.trimmingCharacters(in: .whitespacesAndNewlines) ==
            heldCorrection.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var canSubmitCorrection: Bool {
        guard let text = pendingCorrection, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !activeDesktopTask, !localBusy, !listening, !transcribing, !live,
              pendingText.isEmpty, !writeLocked, overlay.model.confirm == nil, forcedMode == nil,
              searchBoard == nil, laneBoard == nil else { return false }
        if wantsGuidance(text), steeringReview == nil { return true }
        guard let review = steeringReview else {
            return needsCorrectionRewrite || heldCorrection == nil || !TaskSteering.fragment(text)
        }
        return sameCorrectionSession && review.phase == .review &&
            session?.steeringReview?.phase == .review && (wantsGuidance(text) || TaskSteering.edit(text) != nil)
    }

    func submitCorrection() {
        guard canSubmitCorrection, let text = pendingCorrection else { return }
        if wantsGuidance(text) {
            // An edit asking for directions is not a revised write.
            discardCorrection()
            ask(text, preserveDraft: true)
            return
        }
        if steeringReview != nil {
            if session?.submitSteering(text) != true { rewriteCorrection() }
            return
        }
        guard !needsCorrectionRewrite else { rewriteCorrection(); return }
        pendingCorrection = nil
        heldCorrection = nil
        ask(text, preserveDraft: true)
    }
}

struct CorrectionEditor: View {
    @ObservedObject var state: AppState
    var close: () -> Void = {}

    private func status(_ review: SteeringReview) -> String {
        switch review.phase {
        case .awaitingStop:
            return tr("正在核对原任务是否已停止。", "Checking that the original task stopped.")
        case .awaitingFrame, .awaitingStart:
            return tr("正在核对新画面和任务编号。仍可取消。", "Checking the fresh frame and new task ID. You can still cancel.")
        default:
            return tr("原任务已停止，未派发输入。仅修改同一窗口内的剩余步骤，不重放原指令。",
                      "The original task stopped before any input. Revise only the remaining steps in this window. The original request will not be replayed.")
        }
    }

    var body: some View {
        if let text = Binding($state.pendingCorrection) {
            let review = state.steeringReview
            let locked = review?.phase == .awaitingFrame || review?.phase == .awaitingStart
            VStack(alignment: .leading, spacing: 10) {
                if let review {
                    HStack {
                        Text(verbatim: review.app + " · " + review.window).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(tr("剩余 \(review.seconds) 秒", "\(review.seconds)s left")).monospacedDigit()
                    }.font(T.callout)
                    Text(status(review)).font(T.body).fixedSize(horizontal: false, vertical: true)
                    if review.phase == .review, !state.wantsGuidance(text.wrappedValue), TaskSteering.edit(text.wrappedValue) == nil {
                        Text(tr("只填写本窗口的改动，限一行、1800 字。跨应用、发送或授权请另写完整指令。",
                                "Enter one change in this window, up to 1,800 characters on one line. Start a new request for other apps, sending or permissions."))
                            .font(T.callout).fixedSize(horizontal: false, vertical: true)
                    }
                } else if state.wantsGuidance(text.wrappedValue) {
                    Text(tr("原任务不会自动继续。确认后只提供指引，不代你操作。", "The previous task will not resume. Confirm to get instructions only."))
                        .font(T.body).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(tr("无法沿用原任务。请先核对已发生的操作，再重新输入完整的剩余步骤。原改口不会直接发送。",
                            "The original context is unavailable. Check what already happened and re-enter the remaining steps in full. The correction won’t be sent on its own."))
                        .font(T.body).fixedSize(horizontal: false, vertical: true)
                }
                TextField(review != nil ? tr("只写要改的地方", "What should change?") : tr("新的完整指令", "New request"),
                          text: text, axis: .vertical)
                    .lineLimit(2...5).textFieldStyle(.roundedBorder).disabled(locked || state.needsCorrectionRewrite)
                HStack {
                    Button(tr("丢弃", "Discard")) { state.discardCorrection(); close() }.buttonStyle(LinkButton())
                    Spacer()
                    if review != nil {
                        Button(tr("重新写", "Start over")) { state.rewriteCorrection() }
                            .buttonStyle(LinkButton()).disabled(locked)
                        Button(state.wantsGuidance(text.wrappedValue) ? tr("仅获取指引", "Get instructions") : tr("确认改口", "Apply correction")) { state.submitCorrection() }
                            .buttonStyle(OBSecondaryButton()).disabled(!state.canSubmitCorrection)
                    } else if state.needsCorrectionRewrite {
                        Button(tr("重写完整指令", "Rewrite in full")) { state.rewriteCorrection() }
                            .buttonStyle(OBSecondaryButton())
                    } else {
                        Button(state.wantsGuidance(text.wrappedValue) ? tr("仅获取指引", "Get instructions") : tr("按新指令执行", "Submit new request")) { state.submitCorrection(); close() }
                            .buttonStyle(OBSecondaryButton()).disabled(!state.canSubmitCorrection)
                    }
                }
            }
        }
    }
}
