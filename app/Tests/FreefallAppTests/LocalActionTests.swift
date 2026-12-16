import AppKit
import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

@Suite struct LocalActionTests {
    @MainActor @Test func automaticActionsRequireInformedIdleOptInAndCanBeRevoked() {
        let s = onboardingState()
        #expect(s.confirmRisky)
        #expect(!s.setAutomaticActions(true))
        s.localBusy = true
        #expect(!s.setAutomaticActions(true, acknowledged: true))
        s.localBusy = false
        #expect(s.setAutomaticActions(true, acknowledged: true))
        #expect(!s.confirmRisky)
        #expect(!AppState(store: s.defaults).confirmRisky)
        #expect(s.setAutomaticActions(false))
        #expect(AppState(store: s.defaults).confirmRisky)
    }

    @MainActor @Test func draftRoutesAreLocalAndNeverRunFromReplays() {
        let s = onboardingState()
        s.mode = .background
        s.status = .connecting
        var opened = 0
        let bar = FloatingBar(state: s, expand: { opened += 1 })
        let phrase = "打开微信在微信群山地车里发送一条消息说你好。"
        s.submitTranscript(phrase)
        #expect(s.chatDraft == ChatDraft(kind: .group, recipient: "山地车", body: "你好"))
        #expect(opened == 0 && bar.hasDetails && !s.localBusy && s.pendingText.isEmpty)
        s.ask("打开一个 word 文档，新建一个 word 文档，在里面输入唐诗300首这几个字。")
        #expect(s.documentDraft == DocumentDraft(kind: .newWord, body: "唐诗300首"))
        #expect(s.chatDraft == nil && opened == 0 && bar.hasDetails && s.pendingText.isEmpty)
        var reviewed = 0
        bar.openStatus { reviewed += 1 }
        #expect(reviewed == 1 && opened == 0)
        s.ask(phrase, replay: true)
        #expect(s.pendingText.first?.replay == true)
        #expect(s.chatDraft == nil && s.documentDraft == nil && opened == 0 && !bar.hasDetails)
        bar.openStatus { reviewed += 1 }
        #expect(reviewed == 1 && opened == 1)
    }

    @MainActor @Test func notesAndChatShowAnOfferWithoutLaunchingTheCommandBox() {
        let s = onboardingState()
        s.mode = .background
        s.status = .connecting
        var opened = false
        let bar = FloatingBar(state: s, expand: { opened = true })
        Lang.$override.withValue(.chinese) {
            s.submitTranscript("在备忘录里用画笔画小猪")
            #expect(s.documentDraft?.kind == .notesDrawing && !s.localBusy)
            #expect(bar.title.contains("暂不支持画笔") && bar.status.contains("小猪图片"))
            #expect(s.pendingText.isEmpty && s.lastDocument == nil && !opened)
            s.submitTranscript("微信给小林发一条消息说明天见")
            #expect(s.chatDraft?.recipient == "小林" && s.documentDraft == nil)
            #expect(bar.title.contains("未发送") && !bar.status.contains("小林"))
            #expect(s.pendingText.isEmpty && !s.localBusy && !opened)
            s.endLocal("无法核对聊天对象", ok: false)
            #expect(s.chatDraft != nil && bar.status.contains("原因") && !opened)
            var reviewed = false
            bar.openStatus { reviewed = true }
            #expect(reviewed && !opened)
            s.discardDraft()
            #expect(!bar.hasDetails)
            s.voiceError("听写超时")
            #expect(bar.hasDetails && bar.status.contains("查看原因"))
            #expect(s.floatingNotice?.text == "听写超时" && !opened)
        }
    }

    @MainActor @Test func automaticCursorIgnoresLegacyFollowingAndRespectsOptOut() {
        let s = onboardingState()
        s.defaults.set(true, forKey: "followCursor")
        s.showBuddy = false
        let restored = AppState(store: s.defaults)
        #expect(restored.overlay.model.automaticCursor && !restored.overlay.model.followPointer)
        #expect(!restored.overlay.model.visible && restored.overlay.model.statusInBar)
        restored.showBuddy = true
        restored.showFloatingBar = false
        #expect(restored.overlay.model.visible && !restored.overlay.model.statusInBar)
    }

    @MainActor @Test func localActionsRespectModesScopeConsentAndCancellation() {
        let state = onboardingState()
        state.mode = .dryRun
        let app = WeChatSearch.app
        #expect(state.localDenial(for: app) != nil)
        state.mode = .guide
        #expect(state.localDenial(for: app) != nil)
        state.mode = .background
        #expect(state.localDenial(for: app) == nil)
        state.captureMode = .app
        state.privateApp = "备忘录"
        #expect(state.localDenial(for: app) != nil)
        #expect(state.localDenial(for: "com.apple.Notes") == nil)
        state.privateApp = "微信"
        #expect(state.localDenial(for: app) == nil)
        let ticket = state.beginLocal("Working")
        #expect(state.localDenial(for: app) != nil)
        state.overlay.model.onStop?()
        #expect(state.localTicket != ticket && !state.localBusy)
        state.consent = Disclosure.Consent()
        #expect(state.localDenial(for: app) != nil)
    }

    @Test func voiceChatNamesAndCategoriesRemainEditable() {
        let direct = ChatDraft(kind: .person, recipient: "小林", body: "你好")
        #expect(ChatDraft.parse("打开微信给小林发送一条消息说你好。") == direct)
        #expect(ChatDraft.parse("打开微信给海风这个群里发一个你好。") ==
            ChatDraft(kind: .group, recipient: "海风", body: "你好"))
        #expect(ChatDraft.parse("打开微信在微信群家人群里发消息说明天见。") ==
            ChatDraft(kind: .group, recipient: "家人群", body: "明天见"))
        #expect(ChatDraft.parse("打开微信给公众号发个你好")?.valid == false)
        #expect(ChatDraft.parse("在一个群里发消息")?.valid == false)
        #expect(ChatDraft.parse("打开微信") == nil)
        #expect(!ChatDraft(kind: .person, recipient: "小林", body: "第一行\n第二行").valid)
    }

    @Test func groupsRequireOneExactResultAndIndependentGroupHeader() {
        let g = ChatDraft(kind: .group, recipient: "骑行", body: "你好")
        let p = ChatDraft(kind: .person, recipient: "骑行", body: "你好")
        let rows = ["联系人", "骑行", "群聊", "骑行俱乐部", "骑行", "公众号", "骑行", "聊天记录", "骑行"]
            .map { WeChatSearch.Row(name: $0, selectable: true) }
        #expect(WeChatSearch.candidate(rows, for: g) == 4)
        #expect(WeChatSearch.candidate(rows, for: p) == 1)
        #expect(WeChatSearch.candidate(Array(rows.dropFirst(5)), for: g) == nil)
        #expect(WeChatSearch.candidate(Array(rows.prefix(4)), for: g) == nil)
        #expect(WeChatSearch.candidate(rows + [rows[2], rows[4]], for: g) == nil)
        #expect(WeChatSearch.header("骑行（18）", matches: g))
        #expect(!WeChatSearch.header("骑行（18）", matches: p))
        #expect(!WeChatSearch.header("骑行", matches: g))
        #expect(!WeChatSearch.header("骑行俱乐部 (18)", matches: g))
    }

    @MainActor @Test func documentsAndIllustrationRoundTripWithoutOpeningApps() throws {
        #expect(DocumentDraft.parse("在现在打开的这个word文档里输入唐诗 300首。") ==
            DocumentDraft(kind: .existingBlankWord, body: "唐诗 300首"))
        #expect(DocumentDraft.parse("帮我用备忘录里的画笔画一只小猪")?.kind == .notesDrawing)
        #expect(DocumentDraft.parse("不要给我新建Word") == nil)
        #expect(DocumentDraft.parse("打开 Word") == nil)
        for body in ["", "唐诗300首", "引号 \" 示例\n第二段"] {
            let doc = try NativeDocument.docx(body)
            #expect(doc.starts(with: [80, 75]))
        }
        let png = try NativeDocument.picture()
        let bitmap = try #require(NSBitmapImageRep(data: png))
        #expect(bitmap.pixelsWide == 1280 && bitmap.pixelsHigh == 1040)
    }

    @MainActor @Test func rehearsalCannotClaimThatAnAppOpened() {
        let step = Step(id: "a", line: "open \"备忘录\"", text: "已打开备忘录", status: .done, via: "dry-run")
        let t = TaskRecord(id: "a", title: "打开备忘录", state: "done", started: Date(), mode: "dry-run", notes: [step.text])
        #expect(t.isRehearsal)
        #expect(!t.resultNote.contains("已打开"))
        #expect(!t.caption(for: step).contains("已打开"))
    }

    @MainActor @Test func keyboardCaptureCanReleaseRebindAndRejectInUseKeys() throws {
        let s = onboardingState()
        let current = s.companion.talk
        var toggles: [Bool] = []
        s.shortcutRecording = { toggles.append($0) }
        s.recordingShortcut = true
        s.canRegister = { _ in false }
        let key = try #require(Shortcut("option+cmd+k"))
        #expect(s.shortcutProblem(key, others: []) != nil)
        #expect(s.companion.talk == current)
        s.canRegister = { _ in true }
        #expect(s.shortcutProblem(key, others: []) == nil)
        #expect(s.shortcutProblem(key, others: [key]) != nil)
        s.companion.talk = key
        s.recordingShortcut = false
        #expect(toggles == [true, false])
        #expect(CompanionSettings.load(from: s.defaults).talk == key)
        s.speechVocabulary = "晨光，阿禾、小舟; 周四群"
        #expect(s.vocabulary == ["晨光", "阿禾", "小舟", "周四群"])
        let v = CGRect(x: -1440, y: 21, width: 1440, height: 860)
        let point = CommandBox.barOrigin(size: FloatingBar.size, visibleFrame: v)
        #expect(point.y == 59 && point.x == -872)
    }
}
