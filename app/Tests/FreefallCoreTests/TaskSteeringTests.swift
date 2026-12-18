import Foundation
import Testing
@testable import FreefallCore

@Suite struct TaskSteeringTests {
    private func task(_ id: String = "7", _ state: String = "active", origin: String? = "user", revision: String? = nil) -> TaskUpdated {
        var event = TaskUpdated(taskID: id, state: state, title: "Draft", origin: origin)
        event.revision_id = revision
        return event
    }

    private func active() -> TaskSteering {
        var flow = TaskSteering()
        flow.sent(session: "one", trusted: true)
        flow.update(task(), session: "one", now: 0)
        return flow
    }

    private func review() -> TaskSteering {
        var flow = active()
        let nack = flow.interrupt(task: "7", clean: true, now: 1)
        flow.update(task("7", "stopped", revision: nack?.revision_id), session: "one", now: 2)
        return flow
    }

    @Test func optionalWireFieldsPreserveOrdinaryPacketsAndDecodeNumericTaskIDs() throws {
        let plain = try JSONValue.from(InputNack(scope: .escape, cmdIDs: [], released: []))
        #expect(plain == ["scope": "escape", "cmd_ids": [], "released": []])
        #expect(try JSONValue.from(InputTextAppend(text: "a")) == ["text": "a"])
        let old: JSONValue = ["session": "s"]
        let next: JSONValue = ["session": "s", "task_steering": true]
        #expect(try old.decode(SessionCreated.self).task_steering == nil)
        #expect(try next.decode(SessionCreated.self).task_steering == true)
        let event: JSONValue = ["task_id": 7, "state": "stopped", "revision_id": "nonce"]
        let decoded = try event.decode(TaskUpdated.self)
        #expect(decoded.task_id == "7" && decoded.revision_id == "nonce")
    }

    @Test func aSessionOfferDoesNotOverrideTaskSpecificRefusal() throws {
        let event: JSONValue = ["task_id": 7, "title": "compound", "state": "active", "origin": "user", "task_steering": false]
        var flow = TaskSteering()
        flow.sent(session: "one", trusted: true)
        flow.update(try event.decode(TaskUpdated.self), session: "one", now: 0)
        flow.update(task(), session: "one", now: 1)
        #expect(flow.interrupt(task: "7", clean: true, now: 2) == nil)
    }

    @Test func onlyNamedPrivateBackgroundSessionsCanNegotiate() {
        for mode in [InputMode.background, .dryRun, .guide, .drive] {
            for capture in [CaptureMode.app, .screen] {
                let result = TaskSteering.eligible(mode: mode, capture: capture, target: "Notes", enabled: true, blank: false)
                #expect(result == (mode == .background && capture == .app))
            }
        }
        for target in [nil, "", " ", "\n", "A\u{202e}B"] as [String?] {
            #expect(!TaskSteering.eligible(mode: .background, capture: .app, target: target, enabled: true, blank: false))
        }
        #expect(!TaskSteering.eligible(mode: .background, capture: .app, target: "Notes", enabled: false, blank: false))
        #expect(!TaskSteering.eligible(mode: .background, capture: .app, target: "Notes", enabled: true, blank: true))
    }

    @Test func directUserTaskRequiresMatchingSessionAndID() {
        for event in [task(""), task("7", origin: "model"), task("7", origin: nil), task(revision: "old")] {
            var flow = TaskSteering()
            flow.sent(session: "one", trusted: true)
            flow.update(event, session: "one", now: 0)
            #expect(flow.phase == .idle)
        }
        var flow = TaskSteering()
        flow.sent(session: "one", trusted: false)
        flow.update(task(), session: "one", now: 0)
        #expect(flow.phase == .idle)
        flow = active()
        flow.update(task(), session: "other", now: 0)
        #expect(flow.phase == .idle)
        flow = active()
        flow.update(task("8"), session: "one", now: 0)
        #expect(flow.phase == .idle)
    }

    @Test func uncertainQueueBusyAndMissingTaskRefuseRevisionNack() {
        var flow = active()
        #expect(flow.interrupt(task: nil, clean: true, now: 1) == nil)
        flow = active()
        #expect(flow.interrupt(task: "8", clean: true, now: 1) == nil)
        flow = active()
        #expect(flow.interrupt(task: "7", clean: false, now: 1) == nil)
        #expect(flow.interrupt(task: "7", clean: true, now: 2) == nil)
    }

    @Test func escapeNackNonceAndExactEchoOnly() throws {
        var flow = active()
        let interrupted = flow.interrupt(task: "7", clean: true, now: 1)
        let nack = try #require(interrupted)
        let id = try #require(nack.revision_id)
        #expect(UUID(uuidString: id)?.uuidString.lowercased() == id && id[id.index(id.startIndex, offsetBy: 14)] == "4")
        #expect(nack.cmd_ids.isEmpty && nack.released.isEmpty && nack.revision_task == "7" && nack.scope == .escape)
        #expect(flow.approve(text: "取消封面", after: 3, now: 1.2) == false)
        flow.update(task("2", "done"), session: "one", now: 1.3)
        #expect(flow.phase == .awaitingStop)
        for echo in [task("7", "stopped"), task("7", "stopped", revision: id + "a"),
                     task("8", "stopped", revision: id), task("7", "done", revision: id),
                     task("7", "stopped", origin: "model", revision: id)] {
            var copy = flow
            copy.update(echo, session: "one", now: 2)
            #expect(copy.phase == .idle)
        }
        flow.update(task("7", "stopped", revision: id), session: "one", now: 2)
        #expect(flow.phase == .review)
    }

    @Test func exactlyOnceFreshAppendThenNewUserTask() throws {
        var flow = review()
        let token = try #require(flow.revision)
        #expect(flow.approve(text: " 改成下周四 ", after: 3, now: 5) == true)
        #expect(flow.approve(text: "取消封面", after: 3, now: 5) == false)
        let appended = flow.append(frame: 4, captured: 5.25, now: 5.5)
        let payload = try #require(appended)
        #expect(try JSONValue.from(payload) == ["text": "改成下周四", "revision_id": .string(token)])
        #expect(flow.append(frame: 5, captured: 6, now: 6) == nil)
        #expect(flow.phase == .awaitingStart)
        for event in [task("7", revision: token), task("8"), task("8", revision: "old"),
                      task("8", origin: "model", revision: token)] {
            var copy = flow
            copy.update(event, session: "one", now: 6)
            #expect(copy.phase == .idle)
        }
        flow.update(task("8", revision: token), session: "one", now: 6)
        #expect(flow.phase == .running && flow.task == "8" && flow.firstFrame == 4)
    }

    @Test func staleAndMissingFramesNeverAuthorizeAndClockCannotBeExtended() {
        for (frame, captured, now) in [(3, 6.0, 6.0), (4, 4, 6), (4, 5, 6), (4, 7, 6), (4, 6, 8), (4, 14.5, 15)] {
            var flow = review()
            #expect(flow.approve(text: "取消封面", after: 3, now: 5) == true)
            #expect(flow.append(frame: UInt32(frame), captured: captured, now: now) == nil)
            #expect(flow.phase == .idle)
        }
        for now in [76.0, 100.0, 0.0, .infinity, .nan] {
            var expired = review()
            #expect(expired.approve(text: "取消封面", after: 3, now: now) == false)
        }
        var lastSecond = review()
        #expect(lastSecond.approve(text: "下周四", after: 3, now: 75) == true)
        #expect(lastSecond.append(frame: 4, captured: 75.9, now: 76) == nil)
        var late = active()
        let id = late.interrupt(task: "7", clean: true, now: 1)?.revision_id
        late.update(task("7", "stopped", revision: id), session: "one", now: 11)
        #expect(late.phase == .idle)
    }

    @Test func evenOneDispatchedInputDisqualifiesBeforeResult() {
        var flow = active()
        let read = WireCommand(cmdID: "r", line: "wait 100", mode: "background")
        flow.dispatched(read)
        flow.finished(ok: true)
        #expect(flow.completed == 1 && flow.phase == .running)
        flow.dispatched(read)
        #expect(flow.phase == .idle)
        for line in ["type #1 \"Thursday\"", "press #1", "press enter", "open Mail", "click 5 6", "copy 1 2 3 4", "unknown"] {
            var blocked = active()
            blocked.dispatched(WireCommand(cmdID: "x", line: line, mode: "background"))
            #expect(blocked.phase == .idle)
            blocked.finished(ok: true)
            #expect(blocked.phase == .idle)
        }
    }

    @Test func deltaCanBeShortBilingualAndCannotExpandScope() {
        for text in ["改成下周四", "取消封面", "下周四", "skip the cover", "change the date to Thursday", "Thursday"] {
            #expect(TaskSteering.edit(text) == text)
        }
        for text in [" ", "改成下周四\n并抄送", "打开邮件", "取消封面，然后发给乙", "给权限", "密码", "send it",
                     "ｓｅｎｄ it", "paste from clipboard", "upload to https://invalid", "abc\u{202e}def",
                     String(repeating: "甲", count: 1801)] {
            #expect(TaskSteering.edit(text) == nil)
        }
        #expect(TaskSteering.edit(String(repeating: "甲", count: 1800)) != nil)
        #expect(TaskSteering.fragment("取消封面"))
        #expect(TaskSteering.fragment("change the date to Thursday"))
    }
}
