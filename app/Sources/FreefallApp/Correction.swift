import FreefallCore
import SwiftUI

extension AppState {
    var activeDesktopTask: Bool {
        awaitingTaskStart || TaskBook.activeIndex(session: brainSession, in: tasks) != nil ||
        (status == .connected && (label == .thinking || label == .working))
    }

    static func explicitCorrection(_ text: String) -> Bool {
        text.range(of: #"^(?:等等|等一下|不对|先停|停一下|改为|改成|换成|更正|纠正|取消上|wait\b|instead\b|correction\b)"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    func holdCorrection(_ text: String, alreadyStopped: Bool = false) {
        guard !writeLocked, !localBusy else { return }
        if !alreadyStopped { stop() }
        discardDraft()
        speechRetry = false
        floatingNotice = nil
        lastDocument = nil
        pendingCorrection = text
        voiceFeedback = nil
        workflowStatus = nil
        overlay.model.set(state: .paused, text: tr("请核对新指令", "Review new request"))
    }

    var canSubmitCorrection: Bool {
        guard let text = pendingCorrection else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !activeDesktopTask && !localBusy && !listening && !transcribing && !live &&
            pendingText.isEmpty && !writeLocked && overlay.model.confirm == nil && forcedMode == nil
    }

    func submitCorrection() {
        guard canSubmitCorrection, let text = pendingCorrection else { return }
        pendingCorrection = nil
        ask(text, preserveDraft: true)
    }
}

struct CorrectionEditor: View {
    @ObservedObject var state: AppState
    var close: () -> Void = {}
    var body: some View {
        if let text = Binding($state.pendingCorrection) {
            VStack(alignment: .leading, spacing: 10) {
                Text(tr("已请求停止上一项任务。请先核对已发生的操作，再写下剩余步骤。只会提交下面这条指令。",
                        "Stop requested. Check any actions already taken. Enter only the remaining steps below."))
                    .font(T.body).fixedSize(horizontal: false, vertical: true)
                TextField(tr("新的完整指令", "New request"), text: text, axis: .vertical)
                    .lineLimit(2...5).textFieldStyle(.roundedBorder)
                HStack {
                    Button(tr("丢弃", "Discard")) { state.pendingCorrection = nil; close() }.buttonStyle(LinkButton())
                    Spacer()
                    Button(tr("按新指令执行", "Submit new request")) { state.submitCorrection(); close() }
                        .buttonStyle(OBSecondaryButton()).disabled(!state.canSubmitCorrection)
                }
            }
        }
    }
}
