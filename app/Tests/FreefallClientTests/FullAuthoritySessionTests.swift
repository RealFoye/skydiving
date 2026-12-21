import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Full authority on the wire. No socket, frame, AX access or OS event.
@Suite @MainActor struct FullAuthoritySessionTests {
    private final class Wire {
        let client: ClientSession
        var sent: [Envelope] = []

        init(fullAuthority: Bool, mode: InputMode = .background, autoConfirm: Bool? = nil) {
            var config = SessionConfig()
            config.mode = mode
            config.autoConfirm = autoConfirm
            config.driveConsent = mode == .drive
            config.captureEnabled = false
            config.inputTap = false
            config.fullAuthority = fullAuthority
            config.confirmations = !fullAuthority
            client = ClientSession(config: config)
            client.connection.sentTap = { [weak self] in self?.sent.append($0) }
            client.confirmContextProvider = { ConfirmContext(frontmostApp: "Fixture") }
        }

        func event(_ name: String, _ data: JSONValue) {
            client.handle(Envelope(type: name, session: "s", ts: 1, data: data))
        }

        var create: Envelope? { sent.first { $0.type == EventType.sessionCreate } }
        var errors: [String] {
            sent.filter { $0.type == EventType.commandResults }
                .flatMap { $0.data["results"]?.array ?? [] }.map { $0["error"]?.string ?? "ok" }
        }
        var replies: [Bool] { sent.filter { $0.type == EventType.confirmReply }.compactMap { $0.data["approved"]?.bool } }
    }

    /// Exercise the ordinary wire handlers without an input tap, a screen
    /// or a real target. Require the no-input executor before trying lines.
    @Test(arguments: [InputMode.background, .drive])
    func teachingRejectsActingLinesEvenUnderFullAuthority(_ mode: InputMode) throws {
        let w = Wire(fullAuthority: true, mode: mode)
        defer { w.client.close() }
        let client = w.client
        w.event(EventType.sessionCreated, ["session": "s"])
        client.sendText("只教我如何打开一个新文档，不要操作")
        let sample = WireCommand(cmdID: "c0", line: #"open "Fixture""#, mode: mode.rawValue)
        let backend = try #require(client.backend(for: sample))
        try #require(backend.mode == .guide && backend.poster is RecordingPoster)
        #expect(client.providingGuidance && client.config.mode == mode && client.config.fullAuthority)
        #expect(!client.approvedToAct(sample) && !client.insertAnswer("Cannot bypass"))
        #expect(!client.requestWriting(.init(request_id: "ignored", instruction: "Draft")))
        // Before a task id is assigned, an old provider could ask to act.
        w.event(EventType.confirmRequest, ["confirm_id": "a", "cmd_id": "c0", "operation": "press #1",
                                           "summary": "Click", "countdown_s": 5])
        #expect(w.replies == [false])
        w.event(EventType.taskUpdated, ["task_id": "1", "state": "active", "title": "Fixture", "origin": "user"])
        // An unrelated historical stop must not release the guard.
        w.event(EventType.taskUpdated, ["task_id": "old", "state": "stopped", "title": "Earlier"])
        #expect(client.providingGuidance)
        let lines = [#"open "Fixture""#, "click 217 189 left", "double 4 6", "scroll 100 50 0 80", "drag 1 2 3 4",
                     #"type "must not post""#, "press cmd+v", "hold shift", "move 20 40", "focus #2", "press #2",
                     #"type #3 "must not post""#, "copy 1 1 10 10", #"task add "Open Fixture""#, "task activate 2",
                     "task done 2", "unknown future command"]
        for (index, line) in lines.enumerated() {
            let cmd = WireCommand(cmdID: "x\(index)", line: line, mode: mode.rawValue)
            try #require(client.backend(for: cmd)?.mode == .guide)
            w.event(EventType.commands, try JSONValue.from(CommandsEvent(cmds: [cmd])))
        }
        #expect(w.errors == Array(repeating: Executor.guideRefusal, count: lines.count))
        #expect(!client.busy && client.executor.postedCount == 0 && client.executor.held.isEmpty)
        var marks = [String]()
        client.events.guide = { marks.append($0.kind) }
        w.event(EventType.commands, try JSONValue.from(CommandsEvent(cmds: [
            WireCommand(cmdID: "clear", line: "clear", mode: mode.rawValue)
        ])))
        #expect(marks == ["clear"] && w.errors.last == "ok")
        w.event(EventType.taskUpdated, ["task_id": "1", "state": "done", "title": "Fixture"])
        #expect(!client.providingGuidance)
        // A late command is still rejected before any new local request.
        try #require(client.backend(for: sample)?.mode == .guide)
        w.event(EventType.commands, try JSONValue.from(CommandsEvent(cmds: [sample])))
        #expect(w.errors.last == Executor.guideRefusal)
        // While the ordinary request waits for a fresh on-demand frame,
        // the prior provider still has no authority to act.
        client.awaitingFreshFrameAfterResume = true
        client.sendText("打开日历")
        #expect(client.backend(for: sample)?.mode == .guide && !client.approvedToAct(sample))
        #expect(w.sent.filter { $0.type == EventType.inputTextAppend }.count == 1)
        client.flushDeferredAfterResume()
        #expect(client.backend(for: sample) === client.executor && client.approvedToAct(sample))
        #expect(client.executor.postedCount == 0 && client.executor.held.isEmpty)
        #expect(w.sent.filter { $0.type == EventType.inputTextAppend }.map(\.session) == ["s", "s"])
        print("SKYDIVING_LOCAL_GUIDE_CLIENT_RAN")
    }

    @Test func teachingDoesNotRelaxManualGuideOrDryRunAndDoesNotSurviveANewRequest() throws {
        for mode in [InputMode.guide, .dryRun] {
            let w = Wire(fullAuthority: false, mode: mode)
            defer { w.client.close() }
            w.event(EventType.sessionCreated, ["session": "s"])
            w.client.sendText("请只给我步骤")
            #expect(!w.client.providingGuidance && w.client.config.mode == mode)
            let sample = WireCommand(cmdID: "n", line: "press return", mode: mode.rawValue)
            #expect(w.client.backend(for: sample)?.mode == mode)
            #expect(w.client.backend(for: WireCommand(cmdID: "n", line: "press return", mode: "drive")) == nil)
        }
        let w = Wire(fullAuthority: false)
        defer { w.client.close() }
        w.event(EventType.sessionCreated, ["session": "s"])
        w.client.awaitingFreshFrameAfterResume = true
        w.client.sendText("教我怎么做")
        w.event(EventType.labelUpdated, ["label": "Paused"])
        w.event(EventType.taskUpdated, ["task_id": "old", "state": "active", "title": "Late"])
        #expect(w.client.providingGuidance && w.sent.isEmpty)
        w.client.flushDeferredAfterResume()
        #expect(w.sent.filter { $0.type == EventType.inputTextAppend }.count == 1)
        w.client.userStop()
        #expect(w.client.stopped && !w.client.providingGuidance)
        w.client.sendText("搜索「只教我怎么做」")
        let cmd = WireCommand(cmdID: "n", line: "press return", mode: "background")
        #expect(w.client.backend(for: cmd) === w.client.executor && !w.client.approvedToAct(cmd))
        w.client.sendText("Where is the export button?")
        w.event(EventType.error, ["code": "bad_event", "message": "Fixture"])
        #expect(!w.client.providingGuidance && w.client.backend(for: cmd)?.mode == .guide)
        w.client.sendText("打开设置")
        #expect(w.client.backend(for: cmd) === w.client.executor)
    }

    @Test(arguments: [true, false]) func sessionCreateCarriesTheOptInOnlyWhenOn(_ on: Bool) throws {
        let w = Wire(fullAuthority: on)
        defer { w.client.close() }
        w.client.opened()
        let create = try #require(w.create)
        #expect(create.data["full_authority"]?.bool == (on ? true : nil))
        #expect(create.data["confirmations"]?.bool == (on ? false : nil))
    }

    @Test(arguments: [true, false]) func aPromptFromTheBrainIsAnsweredOnlyUnderFullAuthority(_ on: Bool) {
        let w = Wire(fullAuthority: on)
        defer { w.client.close() }
        w.event(EventType.sessionCreated, ["session": "s"])
        w.event(EventType.confirmRequest, ["confirm_id": "c1", "cmd_id": "x", "operation": "press #1",
                                           "summary": "Send", "countdown_s": 5])
        // Without an overlay and outside dry-run the headless answer is no.
        #expect(w.replies == [on])
    }

    /// The author's task (2026-12-19 15:15): Baidu results, then `click 217
    /// 189` on the official site. The brain asked no one, so without this the
    /// client refused the click with confirmation_required.
    @Test(arguments: [true, false]) func aPointerClickRunsUnderFullAuthorityWithoutAPrompt(_ on: Bool) {
        let w = Wire(fullAuthority: on)
        defer { w.client.close() }
        let click = WireCommand(cmdID: "c2", line: "click 217 189 left", mode: "drive")
        #expect(w.client.approvedToAct(click) == on)
        // Without full authority only the user's yes to that command counts.
        w.event(EventType.sessionCreated, ["session": "s"])
        w.event(EventType.confirmRequest, ["confirm_id": "c9", "cmd_id": "c3", "operation": "click 1 1",
                                           "summary": "Click", "countdown_s": 5])
        let other = WireCommand(cmdID: "c3", line: "click 1 1 left", mode: "drive")
        #expect(w.client.approvedToAct(other) == on)
    }

    /// Through the real command path. No frame was sent, so a click that gets
    /// past the approval check stops at planning (no_frame_mapping): nothing
    /// is ever posted, in either case.
    @Test(arguments: [true, false]) func theClientRunsAnUnaskedClickOnlyUnderFullAuthority(_ on: Bool) async throws {
        let w = Wire(fullAuthority: on, mode: .drive)
        defer { w.client.close() }
        w.event(EventType.sessionCreated, ["session": "s"])
        w.event(EventType.commands, ["cmds": [["cmd_id": "c1", "line": "click 217 189 left", "mode": "drive"]]])
        for _ in 0..<200 where w.errors.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(w.errors == [on ? "no_frame_mapping" : "confirmation_required"])
        #expect(w.client.executor.postedCount == 0)
    }

    /// A picture is dozens of strokes: the user's yes to the first pen stroke
    /// covers the rest of that drawing (same task, same app in front), and
    /// nothing else. Another task asks again.
    @Test func oneYesToAStrokeCoversTheRestOfThatDrawingOnly() {
        // The headless stand-in for the user's yes (dry-run only).
        let w = Wire(fullAuthority: false, mode: .dryRun, autoConfirm: true)
        defer { w.client.close() }
        w.event(EventType.sessionCreated, ["session": "s"])
        w.event(EventType.taskUpdated, ["task_id": "t1", "state": "active", "title": "画一只小猪", "origin": "user"])
        let next = WireCommand(cmdID: "c2", line: "drag 40 40 50 50 60 60", mode: "drive")
        #expect(!w.client.approvedToAct(next))
        w.event(EventType.confirmRequest, ["confirm_id": "k1", "cmd_id": "c1", "operation": "drag 10 10 20 20 30 30",
                                           "summary": "画图", "countdown_s": 5])
        #expect(w.replies == [true])
        #expect(w.client.approvedToAct(next))
        #expect(!w.client.approvedToAct(WireCommand(cmdID: "c3", line: "click 1 1 left", mode: "drive")))
        #expect(!w.client.approvedToAct(WireCommand(cmdID: "c4", line: "drag 1 1 2 2", mode: "drive")))
        w.event(EventType.taskUpdated, ["task_id": "t2", "state": "active", "title": "再画一只", "origin": "user"])
        #expect(!w.client.approvedToAct(next))
    }

    /// A no to the first stroke covers nothing.
    @Test func aNoToAStrokeCoversNothing() {
        let w = Wire(fullAuthority: false, mode: .dryRun, autoConfirm: false)
        defer { w.client.close() }
        w.event(EventType.sessionCreated, ["session": "s"])
        w.event(EventType.taskUpdated, ["task_id": "t1", "state": "active", "title": "画一只小猪", "origin": "user"])
        w.event(EventType.confirmRequest, ["confirm_id": "k1", "cmd_id": "c1", "operation": "drag 10 10 20 20 30 30",
                                           "summary": "画图", "countdown_s": 5])
        #expect(w.replies == [false])
        #expect(!w.client.approvedToAct(WireCommand(cmdID: "c2", line: "drag 40 40 50 50 60 60", mode: "drive")))
    }
}
