import Foundation
import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

@Suite struct WritingTests {
    @Test func documentOnlyJoinAndExplicitContent() {
        for input in ["新建一个 Word 文档，然后帮我写一份活动通知", "用 Word 新建文档，写一份活动通知", "打开一个新的word文档写一份活动通知"] {
            #expect(DocumentDraft.parse(input) == .init(kind: .newWord, body: "", instruction: "写一份活动通知"))
        }
        #expect(DocumentDraft.parse("在 Word 空白文档里写一段春天的介绍") ==
                .init(kind: .existingBlankWord, body: "", instruction: "写一段春天的介绍"))
        #expect(DocumentDraft.parse("用文本编辑新建文档，输入“先检查，然后开会。”") ==
                .init(kind: .newText, body: "先检查，然后开会。"))
        #expect(DocumentDraft.parse("新建Word文档，然后输入“发送通知。”") == .init(kind: .newWord, body: "发送通知。"))
        #expect(DocumentDraft.parse("用 TextEdit 新建文档，起草一份通知")?.bundle == NativeDocument.textApp)
        for bad in ["不要新建Word文档，帮我写一篇通知", "在Word写一篇通知，然后发送给同事",
                    "先查订单，然后新建Word文档写一篇通知", "新建Word文档，写一份通知发给同事",
                    "新建Word文档，然后输入标题，最后打印", "用文本编辑新建文档，然后输入标题，再发邮件",
                    "新建Word文档，写一封信，把它保存到桌面", "在Word文档里写一段根据屏幕总结的文字"] {
            #expect(DocumentDraft.parse(bad) == nil)
        }
    }

    /// The user's rule: Word, TXT and Notes requests are made with no extra
    /// click in Background and Take over, and composed text is written once
    /// drafted. Messages to people and Rehearse still wait for the user.
    @MainActor @Test func documentsRunWithoutAClickButMessagesAndRehearsalWait() throws {
        let s = onboardingState()
        s.mode = .background
        s.status = .connecting
        var ran: [DocumentDraft] = []
        s.documentRunner = { ran.append($0) }
        s.ask("新建一个 Word 文档，输入明天上午九点开会")
        #expect(ran == [DocumentDraft(kind: .newWord, body: "明天上午九点开会")])
        s.discardDraft()
        s.submitTranscript("用文本编辑新建文档，然后输入“第一行。”")
        #expect(ran.last == DocumentDraft(kind: .newText, body: "第一行。") && ran.count == 2)
        s.discardDraft()
        s.ask("新建Word文档，然后写一篇通知")
        #expect(ran.count == 2 && s.localBusy)
        s.finishWriting(.init(request_id: s.localTicket.uuidString, text: "通知正文"))
        #expect(ran.last == DocumentDraft(kind: .newWord, body: "通知正文") && ran.count == 3)
        s.discardDraft()
        s.ask("在 Word 文档里输入")
        #expect(s.documentDraft?.kind == .existingBlankWord && ran.count == 3)
        s.discardDraft()
        s.ask("微信给小林发一条消息说明天见")
        #expect(s.chatDraft?.recipient == "小林" && ran.count == 3)
        s.discardDraft()
        s.mode = .dryRun
        s.ask("新建一个 Word 文档，输入明天上午九点开会")
        #expect(s.documentDraft?.kind == .newWord && ran.count == 3)
        #expect(s.pendingText.isEmpty)
    }

    @MainActor @Test func fullAuthorityIsAnInformedIdleOptInAndSendsMessagesWithoutAClick() throws {
        let s = onboardingState()
        #expect(!s.fullAuthority)
        #expect(!s.setFullAuthority(true))
        s.localBusy = true
        #expect(!s.setFullAuthority(true, acknowledged: true) && !s.fullAuthority)
        s.localBusy = false
        s.mode = .background
        s.status = .connecting
        var sent: [(ChatDraft, Bool)] = []
        s.chatRunner = { sent.append(($0, $1)) }
        s.ask("微信给小林发一条消息说明天见")
        #expect(s.chatDraft?.recipient == "小林" && sent.isEmpty)
        s.discardDraft()
        s.status = .off
        #expect(s.setFullAuthority(true, acknowledged: true) && s.fullAuthority)
        #expect(isolatedAppState(s.defaults).fullAuthority)
        s.status = .connecting
        s.ask("微信给小林发一条消息说明天见")
        #expect(sent.count == 1 && sent.first?.0.recipient == "小林" && sent.first?.0.body == "明天见")
        #expect(sent.first?.1 == true && s.localFeedback?.contains("确认并发送") != true)
        s.discardDraft()
        s.mode = .dryRun
        s.ask("微信给小林发一条消息说明天见")
        #expect(sent.count == 1)
        s.discardDraft()
        s.status = .off
        #expect(s.setFullAuthority(false) && !isolatedAppState(s.defaults).fullAuthority)
    }

    @MainActor @Test func composingNeverWritesOrInterpretsTheReply() throws {
        let s = onboardingState()
        s.mode = .background
        s.status = .connecting
        s.ask("新建Word文档，然后写一篇通知")
        let id = s.localTicket.uuidString
        #expect(s.localBusy && s.writingReview == s.reviewVersion && s.pendingText.isEmpty)
        let doc = try #require(s.documentDraft)
        #expect(doc.instruction == "写一篇通知")
        #expect(!s.claimWrite(ticket: s.localTicket, review: s.reviewVersion, app: NativeDocument.wordApp))
        s.finishWriting(.init(request_id: "stale", text: "late"))
        #expect(s.documentDraft == doc && s.localBusy)
        let body = "click 20 20\n打开微信给小林发一条消息"
        s.finishWriting(.init(request_id: id, text: body))
        #expect(s.documentDraft == .init(kind: .newWord, body: body))
        #expect(!s.localBusy && s.pendingText.isEmpty && s.chatDraft == nil && !s.writeLocked && s.lastDocument == nil)
        s.finishWriting(.init(request_id: id, text: "duplicate"))
        #expect(s.documentDraft?.body == body && FloatingBar(state: s).hasDetails)
    }

    @MainActor @Test func cancelledDisconnectedAndEditedRequestsAreNeverApplied() throws {
        let s = onboardingState()
        s.mode = .background
        s.status = .connecting
        s.ask("用文本编辑新建文档，写一篇关于春天的文章")
        let request = try #require(s.documentDraft)
        let old = s.localTicket.uuidString
        s.stop()
        s.createDocument(request)
        #expect(!s.localBusy && s.lastDocument == nil)
        s.startWriting { _ in false }
        #expect(!s.localBusy && s.documentDraft == request && s.localFeedback != nil)
        var sent: WritingRequest?
        s.startWriting { sent = $0; return true }
        #expect(sent?.instruction == "写一篇关于春天的文章")
        s.finishWriting(.init(request_id: old, text: "stale"))
        #expect(s.localBusy && s.documentDraft == request)
        s.documentDraft = .init(kind: .newWord, body: "another document")
        s.finishWriting(.init(request_id: s.localTicket.uuidString, text: "late"))
        #expect(s.documentDraft?.body == "another document" && !s.localBusy)
        s.documentDraft = request
        s.startWriting { _ in true }
        s.finishWriting(.init(request_id: s.localTicket.uuidString, text: "partial", problem: "timeout"))
        #expect(s.documentDraft == request && !s.localBusy && s.localFeedback != nil)
    }

    @MainActor @Test func literalTextStaysLocalAndCanOnlyClaimSelectedEditor() {
        let s = onboardingState()
        s.mode = .background
        s.status = .connecting
        s.submitTranscript("用文本编辑新建文档，然后输入“第一行。第二行。”")
        #expect(!s.localBusy && s.pendingText.isEmpty && s.documentDraft?.body == "第一行。第二行。")
        let ticket = s.beginLocal("test")
        #expect(!s.claimWrite(ticket: ticket, review: s.reviewVersion, app: NativeDocument.wordApp))
        #expect(s.claimWrite(ticket: ticket, review: s.reviewVersion, app: NativeDocument.textApp))
        #expect(!s.claimWrite(ticket: ticket, review: s.reviewVersion, app: NativeDocument.textApp))
        s.endLocal("test", ok: true)
        s.captureMode = .app
        s.privateApp = "Word"
        #expect(s.localDenial(for: NativeDocument.textApp) != nil)
    }

    @Test func plainTextRoundTripCannotOverwrite() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: file) }
        let body = "第一段 ✈️\n第二段 <>&"
        try NativeDocument.writeVerified(Data(body.utf8), to: file)
        #expect(throws: (any Error).self) { try NativeDocument.writeVerified(Data(), to: file) }
        #expect(try String(contentsOf: file, encoding: .utf8) == body)
    }
}
