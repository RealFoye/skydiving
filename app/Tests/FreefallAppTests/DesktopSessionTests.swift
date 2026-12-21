import Foundation
import Testing
@testable import FreefallApp
@testable import FreefallClient
@testable import FreefallCore

/// Exercise the real callback bindings, with no socket, capture, microphone,
/// input tap, Keychain, user history, document writer or foreground lookup.
@Suite @MainActor struct DesktopSessionTests {
    private final class Journal {
        var saved: [TaskRecord] = []
        var events: [Envelope] = []
        var documents: [DocumentDraft] = []
        var attempts = 0
    }

    @MainActor private struct Fixture {
        let name: String
        let state: AppState
        let log: Journal

        init() throws {
            let suite = "dev.realfoye.skydiving.session-tests." + UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defaults.set(true, forKey: "driveConsent")
            defaults.set(true, forKey: "fullAuthorityV1")
            defaults.set(true, forKey: "automaticActionsAcknowledgedV1")
            defaults.set(true, forKey: "reviewSpeech")
            defaults.set(7, forKey: "countdown")
            let journal = Journal()
            let memory = MemoryStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(suite))
            let s = AppState(store: defaults, memory: memory, history: .init(load: { [] }, save: { journal.saved = $0 }),
                             keyExists: { _ in false }, localEndpoint: { nil })
            s.companion.memoryEnabled = false
            s.macMandarin = false
            s.captureMode = .screen
            s.mode = .background
            s.consent = Disclosure.Consent(accepted: Set(s.recipients(includeLive: false)))
            s.overlay.model.automaticCursor = false
            s.brainKeys = { _ in Issue.record("Unexpected key lookup"); return [:] }
            s.keyIsSaved = { _ in false }
            s.ensureBrain = { _, _ in journal.attempts += 1 }
            s.documentRunner = { journal.documents.append($0) }
            s.chatRunner = { _, _ in Issue.record("Unexpected chat delivery") }
            name = suite
            state = s
            log = journal
        }

        func open(_ id: String) -> ClientSession {
            var config = SessionConfig()
            config.mode = state.effectiveMode
            config.driveConsent = state.driveConsent
            config.captureMode = state.captureMode
            config.targetApp = state.captureMode == .app ? state.sharedApp : nil
            config.fullAuthority = state.fullAuthority
            config.confirmations = state.confirmRisky && !state.fullAuthority
            config.captureEnabled = false
            config.inputTap = false
            config.writingDrafts = true
            let client = ClientSession(config: config, overlay: state.overlay)
            client.confirmContextProvider = { ConfirmContext(frontmostApp: "Fixture") }
            let journal = log
            client.connection.sentTap = { journal.events.append($0) }
            state.bindSession(client)
            client.handle(Envelope(type: EventType.sessionCreated, session: id, ts: 0,
                                   data: ["session": .string(id), "writing_draft": true]))
            return client
        }

        func finish() {
            state.closeDesktopSession()
            state.defaults.removePersistentDomain(forName: name)
        }
    }

    private func task(_ client: ClientSession, state: String = "active", id: String = "1",
                      reason: String? = nil) throws {
        var update = TaskUpdated(taskID: id, state: state, title: "Fixture", origin: "user")
        update.stop_reason = reason
        client.handle(Envelope(type: EventType.taskUpdated, session: client.sessionID, ts: 1, data: try JSONValue.from(update)))
    }

    @Test func teachingBypassesNativeDocumentsDeliveryLanesAndSearchWithoutChangingSettings() throws {
        let f = try Fixture()
        defer { f.finish() }
        let s = f.state
        s.presentSearch = { Issue.record("Unexpected search panel") }
        s.presentLanes = { Issue.record("Unexpected lane panel") }
        let client = f.open("same")
        let examples = [
            "请问，如何用 Word 新建文档？",
            "用文本编辑新建文档，输入会议纪要。不要操作",
            "只教我在备忘录里画一只小猪",
            "请只告诉我怎么新建 Word 文档，然后写一篇通知",
            "用微信给小李发消息说明天上午九点见。不要替我操作",
            "只给步骤，同时在 Safari 查天气，在日历查看日程",
            "查一下新馆哪年开放，整理成 Word 文档保存到下载文件夹，注明来源。不要操作",
            "只告诉我怎么在当前画布上画树",
            "教我打开浏览器，然后搜索敦煌"
        ]
        for (n, text) in examples.enumerated() {
            s.ask(text)
            let sent = f.log.events.filter { $0.type == EventType.inputTextAppend }
            try #require(sent.count == n + 1)
            #expect(sent.last?.data == ["text": .string(text)] && sent.last?.session == "same", "\(text)")
            #expect(client.providingGuidance && s.session === client && s.activeDesktopTask)
            #expect(FloatingBar(state: s).status == tr("本次仅指引", "Instructions only"))
            #expect(s.searchBoard == nil && s.laneBoard == nil && s.sourceBinding == nil)
            #expect(!s.hasDraft && !s.localBusy && !s.writingSent && s.lastDocument == nil)
            try task(client, id: String(n + 1))
            try task(client, state: "done", id: String(n + 1))
            #expect(!client.providingGuidance && !s.activeDesktopTask)
            let row = try #require(f.log.saved.first)
            #expect(row.guidanceOnly == true && row.mode == "background")
            #expect(row.receiptSummary.contains(tr("仅指引", "Instructions only")))
        }
        #expect(f.log.documents.isEmpty && f.log.attempts == 0 && s.pendingText.isEmpty)
        #expect(s.mode == .background && s.effectiveMode == .background && s.forcedMode == nil)
        #expect(s.fullAuthority && s.driveConsent && !s.confirmRisky && s.reviewSpeech && s.countdown == 7)
        s.ask("用文本编辑新建文档，输入第一份")
        #expect(f.log.documents.count == 1 && !s.localBusy && s.session === client)
        print("SKYDIVING_LOCAL_GUIDE_APP_RAN")
    }

    @Test func privateTeachingDoesNotChangeTheTargetOrTheNextOrdinaryRequest() throws {
        let f = try Fixture()
        defer { f.finish() }
        let s = f.state
        s.mode = .drive
        s.privateApp = "Fixture"
        s.captureMode = .app
        let consent = s.consent
        let client = f.open("private")
        s.ask("这个按钮在哪里")
        try task(client)
        let working = Envelope(type: EventType.labelUpdated, session: "private", ts: 1, data: ["label": "Working"])
        client.handle(working)
        #expect(s.label == .thinking && !s.canChangeConfirmation)
        #expect(s.mode == .drive && client.config.mode == .drive && client.config.driveConsent)
        #expect(client.config.targetApp == "Fixture" && client.config.captureMode == .app && client.config.fullAuthority)
        #expect(client.providingGuidance && s.consent == consent && s.reviewSpeech)
        let refused = WireCommand(cmdID: "unsafe", line: #"type "private payload""#, mode: "drive")
        try #require(client.backend(for: refused)?.mode == .guide)
        client.handle(Envelope(type: EventType.commands, session: "private", ts: 2,
                               data: try JSONValue.from(CommandsEvent(cmds: [refused]))))
        #expect(s.tasks.first?.steps.first?.failureCode == "guide_mode")
        #expect(client.executor.postedCount == 0 && !s.tasks[0].receiptSummary.contains("private payload"))
        try task(client, state: "done")
        client.handle(working)
        try task(client)
        #expect(!s.activeDesktopTask && s.tasks[0].landed && s.label == .idle)
        s.ask("用浏览器搜索“怎么在画布上画树”")
        try task(client, id: "2")
        let cmd = WireCommand(cmdID: "next", line: "click 1 1", mode: "drive")
        #expect(!client.providingGuidance && client.backend(for: cmd) === client.executor)
        #expect(s.tasks[0].guidanceOnly == nil && s.tasks[1].guidanceOnly == true)
        #expect(f.log.events.filter { $0.type == EventType.inputTextAppend }.map(\.session) == ["private", "private"])
        #expect(s.session === client && s.captureMode == .app && s.sharedApp == "Fixture")
        #expect(s.defaults.string(forKey: "mode") == "drive" && s.defaults.bool(forKey: "fullAuthorityV1"))
    }

    @Test func queuedNoActionRequestNeverFlushesAlongsideAnUnsentAction() throws {
        let f = try Fixture()
        defer { f.finish() }
        let s = f.state
        s.ask("打开日历")
        let teaching = "不要操作，告诉我怎么新建 Word 文档"
        s.ask(teaching)
        s.ask("用文本编辑新建文档，输入第二份")
        #expect(f.log.attempts == 1 && s.pendingText.map(\.text) == [teaching])
        #expect(f.log.documents.isEmpty && !s.hasDraft)
        let client = f.open("queue")
        #expect(client.providingGuidance && s.pendingText.isEmpty)
        #expect(f.log.events.filter { $0.type == EventType.inputTextAppend }.map { $0.data["text"]?.string } == [teaching])
        try task(client)
        try task(client, state: "done")
        s.ask("用文本编辑新建文档，输入第二份")
        #expect(f.log.documents.count == 1)
    }

    @Test(arguments: [true, false])
    func switchingToInstructionsMidTaskRequiresReviewAndNeverRevisesAWritingTask(_ speech: Bool) throws {
        let f = try Fixture()
        defer { f.finish() }
        let s = f.state
        let client = f.open("interrupt")
        s.ask("打开日历")
        try task(client)
        let teaching = speech ? "只告诉我怎么做，不要操作" : "不要操作，教我怎样新建 Word 文档"
        if speech {
            s.beginCorrection(clip: UUID())
            s.dictationIsCorrection = true
            s.submitTranscript(teaching)
        } else {
            s.ask(teaching)
        }
        #expect(s.pendingCorrection == teaching && s.steeringReview == nil && client.stopped)
        #expect(!s.canSubmitCorrection && !client.providingGuidance)
        s.submitCorrection()
        try task(client, state: "stopped", reason: "escape")
        #expect(f.log.events.filter { $0.type == EventType.inputTextAppend }.count == 1)
        #expect(s.canSubmitCorrection)
        s.pendingCorrection = "改成明天"
        #expect(!s.canSubmitCorrection)
        s.pendingCorrection = teaching
        s.submitCorrection()
        let requests = f.log.events.filter { $0.type == EventType.inputTextAppend }
        #expect(requests.count == 2 && requests.last?.data == ["text": .string(teaching)])
        #expect(client.providingGuidance && s.pendingCorrection == nil && !s.hasDraft)
        #expect(f.log.documents.isEmpty && s.tasks[0].userStopped && s.session === client)
    }

    @Test(arguments: [true, false])
    func aFinalSpokenGuideUsesTheExistingReviewChoiceWithoutReadingThePointer(_ review: Bool) async throws {
        let f = try Fixture()
        defer { f.finish() }
        let s = f.state
        s.reviewSpeech = review
        let client = f.open("caption")
        let id = UUID()
        let teaching = "请只给我步骤，打开记事本输入一段话"
        s.draft = "preserve"
        s.dictationID = id
        s.transcribing = true
        s.speechCaption = SpeechCaption(id: id)
        s.speechCaption?.release()
        let before = ContinuousClock.now
        await s.offerTranscript(teaching, id: id, pointer: .init(x: 10, y: 20))
        if review {
            #expect(s.transcriptAwaitsReview && !client.providingGuidance)
            s.confirmCaption(id: id, explicit: false)
            #expect(f.log.events.filter { $0.type == EventType.inputTextAppend }.isEmpty)
            s.confirmCaption(id: id)
        } else {
            #expect(before.duration(to: .now) >= .milliseconds(300))
        }
        let requests = f.log.events.filter { $0.type == EventType.inputTextAppend }
        #expect(requests.count == 1 && requests.first?.data == ["text": .string(teaching)])
        #expect(s.draft == "preserve" && s.reviewSpeech == review && s.speechCaption == nil)
        #expect(client.providingGuidance && !s.hasDraft && f.log.documents.isEmpty)
    }

    @Test func disconnectRetiresOnlyTheOwningTasksAndAllowsAFreshRequest() throws {
        let f = try Fixture()
        defer { f.finish() }
        let s = f.state
        let client = f.open("first")
        s.tasks = [TaskRecord(id: "prior", run: "first-other/1", title: "Other", state: "active",
                              started: Date(), mode: "background")]
        s.ask("打开日历")
        try task(client)
        try task(client, state: "queued", id: "2")
        try task(client, state: "done", id: "3")
        client.events.commandDone(WireCommand(cmdID: "same", line: "wait 100", mode: "background"),
                                  ExecOutcome(ok: true, via: "noop"))
        client.events.label(.init(label: "Working", detail: "steps:1/3/1"))
        let question = TaskQuestion(taskID: "1", questionID: String(repeating: "b", count: 32),
                                    prompt: "private prompt", timeout: 180)
        client.handle(Envelope(type: EventType.taskQuestion, session: "first", ts: 2, data: try JSONValue.from(question)))
        #expect(s.question == question && s.activeDesktopTask && s.workflowStatus != nil)
        client.events.disconnected("private network error")
        #expect(s.session == nil && s.brainSession == nil && s.label == .idle && s.workflowStatus == nil)
        #expect(!s.activeDesktopTask && !s.awaitingTaskStart && s.pendingText.isEmpty && s.canChangeConfirmation)
        #expect(s.question == nil && s.questionStarted == nil && !client.answerQuestion(question, text: "late"))
        #expect(!FloatingBar(state: s).busy && FloatingBar(state: s).hasDetails)
        let row = try #require(f.log.saved.first { $0.run == "first/1" })
        #expect(row.sessionEnd == .disconnected && row.questionWaitMs != nil && row.ended != nil)
        #expect(row.steps.map(\.id) == ["same"] && !row.userStopped && !row.landed)
        #expect(!row.receiptSummary.contains("private") && row.receiptSummary.contains(row.resultNote))
        #expect(f.log.saved.first { $0.run == "first/2" }?.sessionEnd == .disconnected)
        #expect(f.log.saved.first { $0.run == "first/3" }?.landed == true)
        #expect(f.log.saved.first { $0.id == "prior" }?.state == "active")
        #expect(f.log.attempts == 0 && f.log.events.filter { $0.type == EventType.inputTextAppend }.count == 1)
        #expect(s.driveConsent && s.fullAuthority && !s.confirmRisky && s.reviewSpeech && s.countdown == 7)

        s.ask("打开提醒事项")
        #expect(f.log.attempts == 1 && s.pendingCorrection == nil && s.pendingText.map(\.text) == ["打开提醒事项"])
        _ = f.open("second")
        let sent = f.log.events.filter { $0.type == EventType.inputTextAppend }
        #expect(sent.map(\.session) == ["first", "second"])
        #expect(sent.map { $0.data["text"]?.string } == ["打开日历", "打开提醒事项"])
    }

    @Test func lateEventsCannotChangeAnotherSessionsClockQuestionOrApproval() throws {
        let f = try Fixture()
        defer { f.finish() }
        let s = f.state
        let old = f.open("old")
        try task(old)
        let current = f.open("new")
        try task(current)
        current.events.commandDone(WireCommand(cmdID: "same", line: "wait 100", mode: "background"),
                                   ExecOutcome(ok: true, via: "noop"))
        let report = try Envelope(type: EventType.clockReport, ts: 1,
                                  data: ["cmd_id": "same", "obs": 111]).payload(ClockReport.self)
        s.overlay.model.requestConfirm(id: "new-confirm", summary: "Check", countdown: 7)
        old.events.clock(report)
        old.events.label(.init(label: "Thinking"))
        old.events.task(.init(taskID: "1", state: "done", title: "late"))
        old.events.question?(.init(taskID: "1", questionID: String(repeating: "a", count: 32), prompt: "late", timeout: 180))
        old.events.disconnected("late")
        old.close()
        #expect(s.session === current && s.status == .connected && s.question == nil && s.label == .idle)
        #expect(s.overlay.model.confirm?.id == "new-confirm")
        #expect(s.tasks[0].run == "new/1" && s.tasks[0].state == "active" && s.tasks[0].steps.first?.see == nil)
        #expect(s.tasks[1].sessionEnd == .closed)
        current.events.clock(report)
        #expect(s.tasks[0].steps.first?.see == 111)
        current.events.disconnected("lost")
        #expect(s.overlay.model.confirm == nil && s.canChangeConfirmation)
        #expect(!f.log.events.contains { $0.type == EventType.confirmReply })
    }

    @Test func userStopWaitsForItsOwnReceiptAndModeChangeDoesNotClaimATransportError() throws {
        let f = try Fixture()
        defer { f.finish() }
        let s = f.state
        let first = f.open("first")
        try task(first)
        s.stop()
        #expect(s.session === first && s.activeDesktopTask && first.stopped)
        try task(first, state: "stopped", reason: "escape")
        first.events.disconnected("lost")
        #expect(s.tasks.first?.userStopped == true && s.tasks.first?.sessionEnd == nil)
        let second = f.open("second")
        try task(second)
        s.mode = .dryRun
        #expect(s.status == .off && s.session == nil && !s.activeDesktopTask)
        #expect(s.tasks.first?.sessionEnd == .closed && !s.tasks[0].userStopped)
        #expect(s.tasks.last?.userStopped == true && f.log.attempts == 0)
    }

    @Test func changingModeCancelsQueuedDryRunBeforeTheFirstSocketOpens() throws {
        let f = try Fixture()
        defer { f.finish() }
        let s = f.state
        var finishStartup: ((BrainProcess.Outcome) -> Void)?
        s.ensureBrain = { _, done in finishStartup = done }
        s.mode = .dryRun
        s.ask("打开日历")
        #expect(s.status == .connecting && s.pendingText.count == 1 && s.session == nil)
        let stale = try #require(finishStartup)
        s.mode = .background
        stale(.failed("stale startup"))
        #expect(s.status == .off && s.pendingText.isEmpty && !s.activeDesktopTask)
        _ = f.open("current")
        #expect(!f.log.events.contains { $0.type == EventType.inputTextAppend })
        s.ask("打开提醒事项")
        #expect(f.log.events.filter { $0.type == EventType.inputTextAppend }.map { $0.data["text"]?.string } == ["打开提醒事项"])
        #expect(s.fullAuthority && !s.confirmRisky && s.reviewSpeech && s.driveConsent)
    }

    @Test func aFragmentAfterDisconnectNeedsReviewButACompleteRequestCanRun() throws {
        let f = try Fixture()
        defer { f.finish() }
        let s = f.state
        let old = f.open("old")
        try task(old)
        old.events.disconnected("lost")
        s.ask("改成下午三点")
        #expect(s.needsCorrectionRewrite && s.steeringReview == nil && s.pendingText.isEmpty)
        #expect(FloatingBar(state: s).hasDetails && f.log.attempts == 0)
        s.submitCorrection()
        #expect(s.pendingCorrection == "" && s.pendingText.isEmpty)
        s.pendingCorrection = "在日历里查看下午三点的安排"
        s.submitCorrection()
        #expect(f.log.attempts == 1 && s.pendingText.map(\.text) == ["在日历里查看下午三点的安排"])
        _ = f.open("new")
        #expect(f.log.events.filter { $0.type == EventType.inputTextAppend }.count == 1)
        #expect(s.pendingCorrection == nil && s.heldCorrection == nil)
    }

    @Test func aLostLookupHasNoFileReceiptAndLateResultsCannotWrite() throws {
        let f = try Fixture()
        defer { f.finish() }
        let s = f.state
        let first = f.open("first")
        s.ask("查一下新馆是哪年开放的，整理成 Word 文档保存到下载文件夹，注明来源")
        let source = try #require(s.sourceBinding?.document)
        var update = TaskUpdated(taskID: "1", state: "active", title: source.lookup, origin: "user")
        update.source_request = source.nonce
        first.events.task(update)
        first.events.disconnected("lost")
        #expect(s.tasks.first?.localFileReceipt == false && s.tasks.first?.sessionEnd == .disconnected)
        #expect(s.sourceBinding == nil && s.lastDocument == nil)
        _ = f.open("second")
        update.state = "done"
        first.events.task(update)
        #expect(s.tasks.count == 1 && !s.tasks[0].landed && !s.localBusy && f.log.documents.isEmpty)
    }

    @Test func lostDraftResponseCannotWriteAndClaimedWritesStayLockedUntilDismissed() throws {
        let f = try Fixture()
        defer { f.finish() }
        let s = f.state
        let client = f.open("first")
        s.ask("新建Word文档，然后写一篇通知")
        let id = s.localTicket.uuidString
        #expect(s.writingSent && s.localBusy)
        client.events.disconnected("lost")
        client.events.writing(.init(request_id: id, text: "late"))
        #expect(!s.localBusy && !s.writingSent && s.writingReview == nil && s.documentDraft?.instruction != nil)
        #expect(f.log.documents.isEmpty && f.log.attempts == 0)
        s.discardDraft()
        let next = f.open("next")
        s.documentDraft = .init(kind: .newText, body: "pending")
        let ticket = s.beginLocal("Test", showCursor: false)
        #expect(s.claimWrite(ticket: ticket, review: s.reviewVersion, app: NativeDocument.textApp))
        next.events.disconnected("lost")
        #expect(s.localBusy && s.localTicket == ticket && s.writeLocked)
        s.stop()
        s.ask("用文本编辑新建文档，输入第二份")
        #expect(!s.localBusy && s.writeLocked && f.log.documents.isEmpty)
        s.discardDraft()
        s.ask("用文本编辑新建文档，输入第二份")
        #expect(f.log.documents.count == 1 && !s.writeLocked)
    }

    @Test func stopAndDisconnectInvalidateDelayedInsertWithoutRevivingTheClient() throws {
        let f = try Fixture()
        defer { f.finish() }
        let s = f.state
        let first = f.open("first")
        s.showAnswer("reply")
        let delayed = try #require(s.prepareInsert())
        #expect(s.insertPending && s.prepareInsert() == nil && FloatingBar(state: s).busy)
        s.stop()
        delayed()
        #expect(first.stopped && !s.insertPending && !f.log.events.contains { $0.type == EventType.answerInsert })
        let second = f.open("second")
        let send = try #require(s.prepareInsert())
        send()
        send()
        #expect(s.insertPending && f.log.events.filter { $0.type == EventType.answerInsert }.count == 1)
        second.events.disconnected("lost")
        let note = s.answerNote
        #expect(note != nil && !s.insertPending && !s.activeDesktopTask)
        _ = f.open("third")
        second.events.commandDone(.init(cmdID: "x", line: "type late", mode: "background"), ExecOutcome(ok: true, via: "noop"))
        #expect(s.answerNote == note && f.log.events.filter { $0.type == EventType.answerInsert }.count == 1)
    }
}
