import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

@Suite struct QuestionTests {
    private let question = TaskQuestion(taskID: "1", questionID: String(repeating: "a", count: 32),
                                        prompt: "Which tab?", timeout: 180)

    @Test func replyIsSingleLineAndBoundToTask() throws {
        let answer = try #require(question.reply("  第 2 个  "))
        #expect(answer.answer == "第 2 个" && answer.task_id == question.task_id)
        #expect(answer.question_id == question.question_id)
        #expect(question.reply("   ") == nil)
        #expect(question.reply("a\nb") == nil)
        #expect(question.reply(String(repeating: "a", count: 1001)) == nil)
        var invalid = question
        invalid.timeout_s = 181
        #expect(invalid.reply("yes") == nil)
        invalid = question
        invalid.question_id = "stale"
        #expect(!invalid.valid)
        invalid = question
        invalid.task_id = "0"
        #expect(!invalid.valid)
    }

    private func event<T: Encodable>(_ type: String, _ data: T, session: String = "fixture") throws -> Envelope {
        Envelope(type: type, session: session, ts: 1, data: try JSONValue.from(data))
    }

    @MainActor @Test func pauseDropsFramesAndRepliesExactlyOnce() throws {
        var cfg = SessionConfig()
        cfg.captureOnDemand = true
        cfg.idleCaptureGrace = 0
        let client = ClientSession(config: cfg)
        var events: [String] = []
        var questions: [TaskQuestion?] = []
        client.captureStarter = { events.append("start") }
        client.captureStopper = { events.append("pause") }
        client.onSendEvent = { type, _ in events.append(type) }
        #expect(!client.capabilities.contains("task.questions"))
        client.events.question = { questions.append($0) }
        #expect(client.capabilities.contains("task.questions"))
        client.handle(try event(EventType.sessionCreated, ["session": "fixture"]))
        let active = TaskUpdated(taskID: "1", state: "active", title: "Title", origin: "user")
        client.handle(try event(EventType.taskUpdated, active))
        client.handle(try event(EventType.taskQuestion, question, session: "different"))
        #expect(questions.isEmpty)
        client.handle(try event(EventType.taskQuestion, question))
        #expect(!client.captureNeeded && !client.captureActive && !client.acceptsTakeover)
        client.sendText("new unrelated task")
        client.startLive()
        client.ensureCaptureRunning()
        #expect(!client.insertAnswer("not an insert"))
        #expect(!client.answerQuestion(question, text: " "))
        #expect(events == ["start", "pause"])
        #expect(client.answerQuestion(question, text: "tab 2"))
        #expect(!client.answerQuestion(question, text: "tab 1"))
        client.handle(try event(EventType.taskQuestion, question))
        #expect(questions == [question, nil] && client.pendingQuestion == nil)
        #expect(events == ["start", "pause", "task.answer", "start"])
        client.close()
    }

    @MainActor @Test func nothingResumesAfterStopOrCompletion() throws {
        for finish in ["escape", "stopped", "done", "disconnected"] {
            var cfg = SessionConfig()
            cfg.captureEnabled = false
            let client = ClientSession(config: cfg)
            client.events.question = { _ in }
            client.handle(try event(EventType.sessionCreated, ["session": "fixture"]))
            var task = TaskUpdated(taskID: "1", state: "active", title: "Title", origin: "user")
            client.handle(try event(EventType.taskUpdated, task))
            client.handle(try event(EventType.taskQuestion, question))
            #expect(client.pendingQuestion == question)
            if finish == "escape" { client.userStop() }
            else if finish == "disconnected" { client.close() }
            else {
                task.state = finish
                client.handle(try event(EventType.taskUpdated, task))
            }
            client.handle(try event(EventType.taskQuestion, question))
            #expect(client.pendingQuestion == nil)
            #expect(!client.answerQuestion(question, text: "late"))
        }
    }

    @MainActor @Test func aForeignTaskListOrClockCannotDismissAnOpenQuestion() throws {
        var config = SessionConfig()
        config.captureEnabled = false
        let client = ClientSession(config: config)
        defer { client.close() }
        var clocks = 0
        client.events.question = { _ in }
        client.events.clock = { _ in clocks += 1 }
        client.handle(try event(EventType.sessionCreated, ["session": "fixture"]))
        var task = TaskUpdated(taskID: "1", state: "active", title: "Title", origin: "user")
        client.handle(try event(EventType.taskUpdated, task))
        client.handle(try event(EventType.taskQuestion, question))
        task.state = "done"
        client.handle(try event(EventType.taskUpdated, task, session: "older"))
        client.handle(try event(EventType.clockReport, ["cmd_id": "same"], session: "older"))
        client.handle(try event(EventType.labelUpdated, ["label": "Listening"], session: "older"))
        client.handle(try event(EventType.sessionCreated, ["session": "older"], session: "older"))
        #expect(client.pendingQuestion == question && client.sessionID == "fixture" && clocks == 0)
        #expect(client.answerQuestion(question, text: "tab 2"))
        #expect(!client.answerQuestion(question, text: "duplicate"))
    }

    @MainActor @Test func closeIsFinalEvenIfInputAndCallbacksArriveAfterwards() throws {
        var config = SessionConfig()
        config.captureEnabled = false
        config.writingDrafts = true
        let client = ClientSession(config: config)
        var packets = [String]()
        var changes = [String]()
        client.onSendEvent = { type, _ in packets.append(type) }
        client.events.label = { changes.append($0.label) }
        client.events.task = { changes.append($0.title) }
        client.events.connected = { changes.append($0.session) }
        client.handle(Envelope(type: EventType.sessionCreated, session: "fixture", ts: 0,
                               data: ["session": "fixture", "writing_draft": true]))
        client.handle(try event(EventType.taskUpdated, TaskUpdated(taskID: "1", state: "active", title: "Title")))
        #expect(client.captureNeeded)
        client.close()
        client.resumeInput()
        client.sendText("late")
        client.startLive()
        client.userStop()
        client.handle(try event(EventType.labelUpdated, ["label": "Thinking"]))
        client.handle(try event(EventType.taskUpdated, TaskUpdated(taskID: "1", state: "done", title: "late")))
        client.handle(try event(EventType.sessionCreated, ["session": "other"], session: "other"))
        #expect(!client.insertAnswer("late"))
        #expect(!client.requestWriting(.init(request_id: "x", instruction: "late")))
        #expect(client.stopped && !client.captureActive && !client.captureNeeded && client.taskElapsedMs == nil)
        #expect(packets.isEmpty && changes == ["fixture", "Title"])
    }

    @MainActor @Test func noModelReplayOrPreviewQuestions() throws {
        for mode in [InputMode.background, .drive, .guide, .dryRun] {
            var cfg = SessionConfig()
            cfg.mode = mode
            cfg.captureEnabled = false
            let client = ClientSession(config: cfg)
            client.events.question = { _ in }
            let offered = client.capabilities.contains("task.questions")
            #expect(offered == (mode == .background || mode == .drive))
            client.handle(try event(EventType.sessionCreated, ["session": "fixture"]))
            let task = TaskUpdated(taskID: "1", state: "active", title: "Title", origin: "model")
            client.handle(try event(EventType.taskUpdated, task))
            client.handle(try event(EventType.taskQuestion, question))
            #expect(client.pendingQuestion == nil)
        }
    }
}
