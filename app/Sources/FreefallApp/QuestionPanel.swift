import AppKit
import FreefallClient
import FreefallCore
import SwiftUI

extension AppDelegate {
    /// The first notice contains no model text. Reveal it only on a user
    /// click, without activating Skydiving over the window being worked on.
    func refreshQuestion(reveal: Bool = false) {
        if state.question == nil || reveal {
            questionPanel?.orderOut(nil)
            questionPanel = nil
        }
        guard let question = state.question, let began = state.questionStarted else { return }
        if let panel = questionPanel { panel.orderFrontRegardless(); return }
        commandPanel?.orderOut(nil)
        let screen = (floatingBar?.screen ?? NSScreen.main)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 900, height: 720)
        let size = CGSize(width: min(reveal ? 470 : 380, screen.width - 24), height: reveal ? 286 : 114)
        let frame = CGRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2,
                           width: size.width, height: size.height)
        let panel = CommandPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        panel.cancelSpeech = { [weak self] in
            if self?.state.question == question { self?.state.stop() }
            return true
        }
        let view = QuestionView(question: question, deadline: began.addingTimeInterval(Double(question.timeout_s)),
                                revealed: reveal, show: { [weak self] in
            if self?.state.question == question { self?.refreshQuestion(reveal: true) }
        }, stop: { [weak self] in
            if self?.state.question == question { self?.state.stop() }
        }, submit: { [weak self] text in
            self?.state.session?.answerQuestion(question, text: text) == true
        })
        panel.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.isRestorable = false
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.setAccessibilityLabel(tr("Skydiving 等你回答", "Skydiving needs your input"))
        questionPanel = panel
        if reveal { panel.makeKeyAndOrderFront(nil) } else { panel.orderFrontRegardless() }
    }
}

private struct QuestionView: View {
    let question: TaskQuestion
    let deadline: Date
    let revealed: Bool
    let show: () -> Void
    let stop: () -> Void
    let submit: (String) -> Bool
    @ViewState private var reply = ""
    @ViewState private var rejected = false
    @FocusState private var typing: Bool

    private func send() {
        guard question.reply(reply) != nil else { return }
        if !submit(reply) { rejected = true }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "questionmark.bubble").foregroundStyle(P.canopy)
                Text(tr("任务已暂停，等你回答", "Task paused for your reply")).font(T.title)
                Spacer()
                Text(deadline, style: .timer).font(T.mono.monospacedDigit()).foregroundStyle(P.ink2)
            }
            if revealed {
                ScrollView {
                    Text(verbatim: question.prompt).font(T.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                TextField(tr("补充当前任务所需的信息", "Add the missing detail"), text: $reply)
                    .textFieldStyle(.roundedBorder).focused($typing).onSubmit(send)
                    .onAppear { typing = true }
                Text(rejected ? tr("回答已失效，请停止并核对任务。", "Reply expired. Stop and review the task.")
                     : tr("回答将发给当前模型。请勿输入密码、验证码或密钥。", "Your reply goes to the current model. Never enter passwords, codes or keys."))
                    .font(T.caption).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(tr("停止任务", "Stop task"), action: stop).buttonStyle(SecondaryButton())
                Spacer()
                if revealed {
                    let valid = question.reply(reply) != nil && !rejected
                    Button(tr("回答并继续", "Reply and continue"), action: send).buttonStyle(PrimaryButton())
                        .disabled(!valid).opacity(valid ? 1 : 0.45)
                } else {
                    Button(tr("查看问题", "Review question"), action: show).buttonStyle(PrimaryButton())
                }
            }
        }
        .foregroundStyle(P.ink)
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surface))
        .onExitCommand(perform: stop)
    }
}
