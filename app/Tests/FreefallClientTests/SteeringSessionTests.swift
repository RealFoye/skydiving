import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// No socket, actual frame, AX access, post, recording or TCC request.
@Suite @MainActor struct SteeringSessionTests {
    private final class Loopback {
        let client: ClientSession
        var sent: [Envelope] = []
        var media: [UInt32] = []
        var order: [String] = []
        var now = 1.0
        var valid = true
        var tableReady = true
        var window: UInt32 = 10
        var writes: [String] = []
        var starts = 0

        init(enabled: Bool = true, replay: Bool = false, origin: String = "user", windows: Int = 1) {
            var config = SessionConfig()
            config.mode = .background
            config.captureMode = .app
            config.targetApp = "Fixture"
            config.inputTap = false
            config.flyToTargets = false
            config.captureOnDemand = true
            config.idleCaptureGrace = 0
            config.reviewDictation = true
            client = ClientSession(config: config)
            client.captureStarter = { [weak self] in self?.starts += 1 }
            client.captureStopper = {}
            client.onSendMedia = { [weak self] packet in
                self?.media.append(packet.seq)
                self?.order.append("frame")
            }
            client.connection.sentTap = { [weak self] event in
                self?.sent.append(event)
                self?.order.append(event.type)
            }
            client.confirmContextProvider = { ConfirmContext(frontmostApp: "Fixture", focusRole: "AXTextArea") }
            client.steering.simulatedClock = { [weak self] in self?.now ?? .infinity }
            client.steering.simulatedWindow = { [weak self] in
                guard let self else { return nil }
                let process = ProcessIdentity(pid: 101, startSec: 88, startUsec: 90)
                let identity = LaneWindowID(process: process, number: self.window, app: "Fixture", title: "Doc")
                return SteeringWindow(identity: identity, matches: { [weak self] in self?.valid == true }, read: { [weak self] _ in
                    guard self?.tableReady == true else { return nil }
                    let field = AXElementInfo(role: "AXTextArea", x: 1, y: 1, w: 20, h: 20, n: 1)
                    return SteeringReading(entries: [], elements: [field], focused: 1, truncated: false)
                }) { [weak self] _, text, allowed in
                    guard let self, self.valid, allowed() else { return ExecOutcome(ok: false, error: "stale_target", via: "none") }
                    self.writes.append(text)
                    return ExecOutcome(ok: true, via: "ax-value", observed: ["value": text])
                }
            }
            event(EventType.sessionCreated, ["session": "s", "task_steering": .bool(enabled), "dictation_review": true])
            client.sendText("Edit the heading", replay: replay)
            frame(4, windows: windows)
            event(EventType.taskUpdated, ["task_id": 7, "state": "active", "origin": .string(origin)])
        }

        func event(_ name: String, _ data: JSONValue, session: String = "s") {
            client.handle(Envelope(type: name, session: session, ts: now, data: data))
        }

        func frame(_ seq: UInt32, windows: Int = 1, complete: Bool = true) {
            let display = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 360, heightPt: 240, scale: 1)
            client.sendFrame(CapturedFrame(jpeg: Data([0xff, 0xd8, 0xff, 0xd9]), seq: seq, ts: now,
                                           width: 360, height: 240, display: display, cropped: true,
                                           windows: windows, complete: complete))
        }

        var nacks: [Envelope] { sent.filter { $0.type == EventType.inputNack } }
        var texts: [Envelope] { sent.filter { $0.type == EventType.inputTextAppend } }
        var token: String? { nacks.first?.data["revision_id"]?.string }

        func echo(_ token: String, session: String = "s") {
            event(EventType.taskUpdated, ["task_id": 7, "state": "stopped", "origin": "user",
                                          "revision_id": .string(token)], session: session)
        }

        func review() throws {
            client.interruptForCorrection()
            let id = try #require(token)
            now += 1
            echo(id)
        }

        func activate(_ token: String) {
            event(EventType.taskUpdated, ["task_id": "8", "state": "active", "origin": "user", "revision_id": .string(token)])
        }

        func approveWrite(table: String, line: String) -> Bool {
            var request = ConfirmRequest(confirmID: "ok", cmdID: "x", summary: "write", countdown: 10)
            request.operation = line
            request.element_table = table
            guard client.proposeSteeredWrite(request) else { return false }
            client.confirmGuard.propose(confirmID: "ok", cmdID: "x", context: client.currentConfirmContext(),
                                        operation: line, table: table)
            client.replyConfirm(id: "ok", approved: true)
            return client.confirmGuard.hasApproval(for: "x")
        }

        func write(_ line: String, table: String, frame: Int = 5, axOnly: Bool = true) {
            event(EventType.commands, ["cmds": [["cmd_id": "x", "line": .string(line), "mode": "background",
                                                "element": ["table": .string(table), "n": 1], "ax_only": .bool(axOnly),
                                                "frame_seq": .number(Double(frame))]]])
        }

        func command(_ line: String, frame: Int = 5) {
            event(EventType.commands, ["cmds": [["cmd_id": "x", "line": .string(line), "mode": "background",
                                                "frame_seq": .number(Double(frame))]]])
        }
    }

    @Test func aTeachingRequestCannotAuthorizeAPreviouslyBoundEdit() throws {
        let f = Loopback()
        defer { f.client.close() }
        try f.review()
        let teaching = "只告诉我怎么做，不要操作"
        try #require(f.client.steeringReview?.phase == .review)
        #expect(!f.client.submitSteering(teaching))
        #expect(f.client.stopped && f.client.steeringReview?.phase == .review && f.writes.isEmpty)
        #expect(f.texts.count == 1)
        f.client.cancelSteering()
        f.client.sendText(teaching)
        f.now += 1
        f.frame(5)
        #expect(f.client.providingGuidance && f.client.steeringReview == nil)
        #expect(f.texts.count == 2 && f.texts.last?.data == ["text": .string(teaching)])
        #expect(f.writes.isEmpty && f.client.executor.postedCount == 0)
    }

    @Test func explicitReviewFreshPrivateFrameAndTaskNonceUnlockExactlyOnce() throws {
        let f = Loopback()
        defer { f.client.close() }
        #expect(f.client.capabilities.contains("task.steer"))
        try f.review()
        let id = try #require(f.token)
        #expect(f.client.stopped && f.client.steeringReview?.phase == .review)
        #expect(f.nacks.count == 1 && f.nacks[0].session == "s")
        #expect(f.nacks[0].data["revision_task"] == "7")
        #expect(f.nacks[0].data["cmd_ids"] == [] && f.nacks[0].data["released"] == [])
        #expect(f.client.submitSteering("改成下周四"))
        #expect(!f.client.submitSteering("取消封面"))
        f.client.flushDeferredAfterResume()
        f.now += 1
        f.frame(5, complete: false)
        #expect(f.texts.count == 1 && f.media == [4])
        f.frame(5)
        #expect(f.starts == 2)
        #expect(f.media == [4, 5] && f.texts.count == 2)
        #expect(f.texts.last?.data == ["text": "改成下周四", "revision_id": .string(id)])
        #expect(f.texts.last?.session == "s" && f.order.suffix(3) == ["frame", EventType.axElements, EventType.inputTextAppend])
        f.command("type \"old\"")
        #expect(f.client.stopped && f.client.inFlight == nil)
        f.activate(id)
        #expect(!f.client.stopped && f.client.steeringReview == nil)
        f.command("open Mail")
        #expect(f.client.stopped && f.writes.isEmpty)
        #expect(f.nacks.last?.data["revision_id"] == nil)
    }

    @Test func speechInterruptionStopsImmediatelyAndTranscriptNeverAuthorizes() throws {
        let f = Loopback()
        defer { f.client.close() }
        let clip = UUID()
        var words = [String]()
        f.client.events.dictation = { words.append($0.text) }
        f.client.interruptForDictation(clip)
        #expect(f.client.stopped && f.nacks.count == 1)
        f.echo(try #require(f.token))
        for token in [UUID(), clip] {
            f.event(EventType.liveTranscript, ["role": "user", "text": "取消封面", "final": true,
                                                "dictation_id": .string(token.uuidString)])
        }
        #expect(words == ["取消封面"])
        #expect(f.texts.count == 1 && f.client.steeringReview?.phase == .review)
        f.client.cancelSteering()
        #expect(!f.client.submitSteering("取消封面"))
        #expect(f.client.stopped && f.texts.count == 1)
    }

    @Test func replayModelNoSupportMultipleWindowsAndQueueAlwaysUsePlainEscape() {
        for f in [Loopback(enabled: false), Loopback(replay: true), Loopback(origin: "model"), Loopback(windows: 2)] {
            defer { f.client.close() }
            f.client.interruptForCorrection()
            #expect(f.nacks.count == 1 && f.token == nil && f.client.stopped)
            #expect(!f.client.submitSteering("改成下周四"))
        }
        let f = Loopback()
        defer { f.client.close() }
        f.client.queue = [WireCommand(cmdID: "q", line: "wait 100")]
        f.client.inFlight = WireCommand(cmdID: "a", line: "type \"uncertain\"")
        f.client.interruptForCorrection()
        #expect(f.token == nil && f.nacks[0].data["cmd_ids"] == ["a", "q"])
        #expect(f.client.queue.isEmpty && f.client.inFlight == nil)
    }

    @Test func untrustedWrongExpiredAndUnsupportedEchoCannotSendDelta() throws {
        for reason in ["wrong", "expired", "session", "absent", "cancel", "close", "sleep"] {
            let f = Loopback()
            defer { f.client.close() }
            f.client.interruptForCorrection()
            let nonce = try #require(f.token)
            switch reason {
            case "wrong": f.echo(nonce + "a")
            case "expired": f.now += 76; f.echo(nonce)
            case "session": f.echo(nonce, session: "other")
            case "absent": f.event(EventType.taskUpdated, ["task_id": 7, "state": "stopped"])
            case "cancel": f.client.userStop(); f.echo(nonce)
            case "close": f.client.close(); f.echo(nonce)
            default: f.client.steeringLostTarget(); f.echo(nonce)
            }
            #expect(!f.client.submitSteering("取消封面"))
            #expect(f.texts.count == 1 && f.client.stopped)
        }
    }

    @Test func changedFocusWindowAndStaleFrameFailClosed() throws {
        for reason in ["focus", "window", "multiple", "old", "cancel", "timeout", "table"] {
            let f = Loopback()
            defer { f.client.close() }
            try f.review()
            #expect(f.client.submitSteering("下周四"))
            f.now += 1
            switch reason {
            case "focus": f.valid = false
            case "table": f.tableReady = false
            case "window": f.window += 1
            case "cancel": f.client.cancelSteering()
            case "timeout": f.now += 15; f.client.steeringTick()
            default: break
            }
            f.frame(reason == "old" ? 4 : 5, windows: reason == "multiple" ? 2 : 1)
            #expect(f.client.stopped && f.client.steeringReview == nil)
            #expect(f.texts.count == 1 && f.media == [4])
        }
    }

    @Test func freshTaskMustEchoBeforeAnyInputAndCannotUseOldFrame() throws {
        for reason in ["wrong", "old", "cancel"] {
            let f = Loopback()
            defer { f.client.close() }
            try f.review()
            let token = try #require(f.token)
            #expect(f.client.submitSteering("Thursday"))
            f.now += 1
            f.frame(5)
            if reason == "cancel" { f.client.cancelSteering() }
            f.activate(reason == "wrong" ? "invalid" : token)
            f.command("type \"old\"", frame: 4)
            #expect(f.client.stopped && f.writes.isEmpty)
        }
    }

    @Test func oldApprovalIsClearedAndNeverCarriedForward() {
        let f = Loopback()
        defer { f.client.close() }
        f.event(EventType.confirmRequest, ["confirm_id": "risk", "cmd_id": "x", "summary": "send", "countdown_s": 5])
        f.client.confirmGuard.bind(cmdID: "x", context: ConfirmContext(frontmostApp: "Fixture"))
        f.client.interruptForCorrection()
        #expect(!f.client.confirmGuard.hasApproval(for: "x") && f.token == nil)
        let count = f.sent.count
        f.client.replyConfirm(id: "risk", approved: true)
        #expect(f.sent.count == count)
    }

    @Test func freshAXTablePrecedesAppendAndCannotAliasOldApproval() throws {
        let f = Loopback()
        defer { f.client.close() }
        let previous = f.client.tables.add([])
        try f.review()
        let id = try #require(f.token)
        #expect(f.client.submitSteering("Thursday"))
        f.now += 1
        f.frame(5)
        let payload = try #require(f.sent.first { $0.type == EventType.axElements })
        let table = try payload.payload(AXElements.self)
        #expect(table.table != previous && table.frame_seq == 5 && table.frame == [360, 240])
        #expect(table.elements?.first?.n == 1 && table.unchanged == nil)
        f.activate(id)
        let line = "type #1 \"Thursday\""
        #expect(!f.approveWrite(table: previous, line: line))
        #expect(!f.approveWrite(table: table.table, line: "type #2 \"Thursday\""))
        #expect(!f.approveWrite(table: table.table, line: "type \"Thursday\""))
        f.now += 1
        f.frame(6)
        #expect(f.sent.last?.data["unchanged"] == true && f.sent.last?.data["table"] == .string(table.table))
        #expect(f.approveWrite(table: table.table, line: line))
        f.write("type #1 \"changed\"", table: table.table)
        #expect(f.client.stopped && f.writes.isEmpty)
    }

    @Test func noUnapprovedOrUnboundInputAndNoAutomaticFallback() throws {
        for reason in ["unapproved", "keys", "old", "expired", "plain"] {
            let f = Loopback()
            defer { f.client.close() }
            try f.review()
            let id = try #require(f.token)
            f.client.resumeInput()
            f.client.sendText("replay", replay: true)
            f.client.startLive()
            #expect(f.client.stopped && f.texts.count == 1)
            #expect(f.client.submitSteering("Thursday"))
            f.now += 1
            f.frame(5)
            f.activate(id)
            let table = try #require(f.client.steering.table)
            let line = "type #1 \"Thursday\""
            if reason != "unapproved" { #expect(f.approveWrite(table: table, line: line)) }
            if reason == "expired" { f.now += 31 }
            if reason == "plain" { f.command("type \"Thursday\"") }
            else { f.write(line, table: table, frame: reason == "old" ? 4 : 5, axOnly: reason != "keys") }
            #expect(f.client.stopped && f.writes.isEmpty)
        }
    }

    @Test func nativeWriteRequiresExactReadbackAndNeverReturnsTheValue() {
        let executor = Executor(mode: .background)
        executor.axTypeSettleTimeout = 0
        for outcome in ["match", "wrong", "uncertain", "secure", "lost", "selection", "unknown"] {
            var value = outcome == "selection" ? "existing" : ""
            var posts = 0
            var field = Executor.AXTextField(isSecure: outcome == "secure",
                readValue: { outcome == "unknown" ? nil : value }, isSettable: { _ in true },
                set: { _, text in
                    posts += 1
                    value = outcome == "wrong" ? "other" : text
                    return outcome != "uncertain"
                })
            field.readRange = { NSRange(location: 0, length: outcome == "selection" ? 3 : 0) }
            let result = SteeringWindow.verifiedWrite(executor, field: field, text: "Thursday") { outcome != "lost" }
            #expect(result.ok == (outcome == "match"))
            #expect(posts == (["match", "wrong", "uncertain"].contains(outcome) ? 1 : 0))
            #expect(result.observed.isEmpty)
        }
    }

    @Test func insertChecksTheCaretAndAbortsIfItMoves() {
        let executor = Executor(mode: .background)
        executor.axTypeSettleTimeout = 0
        for drift in [true, false] {
            var value = "甲乙"
            var reads = 0
            var field = Executor.AXTextField(readValue: { value }, isSettable: { _ in true },
                                             set: { _, text in value = "甲" + text + "乙"; return true })
            field.readRange = {
                reads += 1
                return NSRange(location: drift && reads > 1 ? 2 : 1, length: 0)
            }
            let result = SteeringWindow.verifiedWrite(executor, field: field, text: "周四") { true }
            #expect(result.ok == !drift && result.observed.isEmpty)
            #expect(value == (drift ? "甲乙" : "甲周四乙"))
        }
    }

    @Test func singleDirectAXWriteAndNoRepeatedAttempt() async throws {
        let f = Loopback()
        defer { f.client.close() }
        try f.review()
        let token = try #require(f.token)
        #expect(f.client.submitSteering("Thursday"))
        f.now += 1
        f.frame(5)
        f.activate(token)
        let table = try #require(f.client.steering.table)
        let line = "type #1 \"Thursday\""
        #expect(f.approveWrite(table: table, line: line))
        f.write(line, table: table)
        for _ in 0..<100 where f.client.inFlight != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(f.client.inFlight == nil && f.writes == ["Thursday"])
        let receipt = try #require(f.sent.last { $0.type == EventType.commandResults })
        let result = try receipt.payload(CommandResults.self)
        #expect(result.results.first?.observed == ["via": "ax-value"])
        f.write(line, table: table)
        #expect(f.client.stopped && f.writes == ["Thursday"])
    }
}
