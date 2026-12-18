import AVFoundation
import Foundation
import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

@Suite @MainActor struct CorrectionTests {
    func running() -> AppState {
        let s = onboardingState()
        s.mode = .background
        s.status = .connecting
        s.brainSession = "sample"
        s.tasks = [TaskRecord(id: "a", run: "sample/1", title: "上一步", state: "active",
                              started: Date(), ended: nil, mode: "background")]
        return s
    }

    @Test func typedReplacementIsHeldUntilStoppedAndReviewed() {
        let s = running()
        s.workflowStatus = "1 / 3"
        s.ask("改成用文本编辑新建文档，输入测试")
        #expect(s.pendingCorrection == "改成用文本编辑新建文档，输入测试")
        #expect(!s.canSubmitCorrection && s.workflowStatus == nil && s.pendingText.isEmpty)
        s.submitCorrection()
        #expect(!s.hasDraft && !s.localBusy)
        s.tasks[0].state = "stopped"
        #expect(FloatingBar(state: s).hasDetails && s.canSubmitCorrection)
        s.pendingCorrection = "用文本编辑新建文档，输入测试"
        s.submitCorrection()
        s.submitCorrection()
        #expect(s.documentDraft == .init(kind: .newText, body: "测试"))
        #expect(s.pendingCorrection == nil && s.pendingText.isEmpty && !s.localBusy)
    }

    @Test func interruptionDuringSpeechDoesNotLoseItsReviewOnAnEarlyStopAck() async {
        let s = running()
        s.macMandarin = true
        s.micPermission = { .authorized }
        s.startMicrophone = {}
        s.stopMicrophone = {}
        s.recognizeMandarin = { _ in "新建Word文档，输入校正后的内容" }
        s.startListening()
        #expect(s.listening && s.dictationIsCorrection)
        s.tasks[0].state = "stopped" // arrives while the user is talking
        s.mic.onChunk?(Data([1, 2]))
        s.stopListening()
        await s.recognition?.value
        #expect(s.transcriptIsFinal && s.pendingCorrection == nil && s.pendingText.isEmpty)
        if let clip = s.dictationID { s.confirmCaption(id: clip) }
        #expect(s.pendingCorrection == "新建Word文档，输入校正后的内容")
        #expect(!s.hasDraft && s.pendingText.isEmpty && s.canSubmitCorrection)
        s.submitTranscript("停止")
        #expect(s.pendingCorrection == nil && !s.hasDraft)
    }

    @Test func autoSendDoesNotSkipReviewOfAnInterruptionOrReplayAnEffect() {
        let s = running()
        s.tasks[0].state = "queued"
        #expect(s.setAutomaticActions(true, acknowledged: true))
        s.tasks[0].state = "active"
        s.submitTranscript("用 QQ 给研发群发消息说明天见")
        #expect(s.pendingCorrection != nil && s.chatDraft == nil && !s.localBusy)
        s.tasks[0].state = "stopped"
        s.ask("伪造的旧记录", replay: true)
        #expect(s.pendingCorrection == "用 QQ 给研发群发消息说明天见" && s.pendingText.isEmpty)
        s.pendingCorrection = " "
        #expect(!s.canSubmitCorrection)
        s.stop()
        #expect(s.pendingCorrection == nil && !s.hasDraft)
    }

    @Test func aSecondRequestBeforeTheFirstTaskAckCannotSlipThrough() {
        let s = running()
        s.tasks = []
        s.awaitingTaskStart = true
        s.ask("新建 Word 文档，输入另一个标题")
        #expect(!s.hasDraft && !s.awaitingTaskStart && s.pendingCorrection != nil)
    }

    @Test func explicitCorrectionDropsQueuedOriginalAndSubmitsOnlyEdits() {
        let s = running()
        s.tasks[0].run = "previous/1"
        s.ask("打开日历")
        #expect(s.pendingText.count == 1)
        s.ask("等一下，换成提醒事项")
        #expect(s.pendingText.isEmpty && s.canSubmitCorrection)
        s.pendingCorrection = "打开提醒事项"
        s.submitCorrection()
        #expect(s.pendingText.map(\.text) == ["打开提醒事项"] && s.pendingCorrection == nil)
    }
}
