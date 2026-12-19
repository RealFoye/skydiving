import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Offline protocol exercise. The only AX object is an inert reference to the
/// test process. No OS query, event, microphone, capture or socket is started.
@Suite(.serialized) struct LaneSessionTests {
    @MainActor final class Peer {
        let route: LaneIdentity
        let session: LaneSession
        let gate: LaneGate
        var socket: BrainConnection!
        var messages: [Envelope] = []
        var tags: [String: JSONValue] {
            ["lane_id": .string(route.id), "lane_label": .string(route.window.app), "lane_color": .string(route.hex)]
        }
        var owner: String { "s" + route.id }
        var table: String { route.namespace + "e1" }

        init(_ number: Int = 1, shared: LaneGate? = nil, fullAuthority: Bool = false) throws {
            let pid = ProcessInfo.processInfo.processIdentifier
            let node = AXNode.application(pid: pid)
            let identity = LaneWindowID(process: ProcessIdentity(pid: pid, startSec: 1, startUsec: 1),
                                        number: UInt32(80 + number), app: "Test\(number)", title: "Local title")
            let route = try #require(LaneIdentity(number: number, group: UUID(), window: identity))
            self.route = route
            let window = LaneWindow(identity: identity, root: node, window: node)
            let gate = shared ?? LaneGate(ids: [route.id])
            self.gate = gate
            let url = try #require(URL(string: Freefall.defaultBrainURL))
            session = try #require(LaneSession(lane: route, window: window, goal: "Read task \(number)",
                                               url: url, gate: gate, countdown: 10, fullAuthority: fullAuthority))
            let info = AXElementInfo(role: "AXButton", title: "Review", x: 10, y: 12, w: 22, h: 14, n: 1)
            let snapshot = ElementSnapshot(role: info.role, name: "Review", frame: [10, 12, 22, 14], enabled: true, pid: pid)
            let item = ElementEntry(info: info, actionable: true, snapshot: snapshot, ref: node)
            session.readWindow = { _ in
                LaneWindow.Read(frame: CGRect(x: 0, y: 0, width: 160, height: 90), entries: [item], truncated: false)
            }
            session.inspectControl = { _, _ in
                LaneWindow.Check(context: ConfirmContext(frontmostApp: "A", focusRole: "AXButton"),
                                 focus: nil, label: "Review", center: CGPoint(x: 21, y: 19))
            }
            session.start { [weak self] socket in
                self?.socket = socket
                socket.sentTap = { [weak self] in self?.messages.append($0) }
                socket.onOpen?()
            }
        }

        func send(_ type: String, _ payload: [String: JSONValue], tagged: Bool = true) {
            let data = tagged ? tags.merging(payload) { _, replacement in replacement } : payload
            socket.onEvent?(Envelope(type: type, session: owner, ts: 0, data: .object(data)))
        }

        func connect() async throws {
            send(EventType.sessionCreated, ["session": .string(owner), "brain": "test"])
            try await wait { session.progress.stage == .running }
        }

        func command(_ line: String = "press #1", id: String = "reused") {
            let cmd: JSONValue = ["cmd_id": .string(id), "line": .string(line), "mode": "background", "ax_only": true,
                                  "frame_seq": 1, "element": ["table": .string(table), "n": 1]]
            send(EventType.commands, ["cmds": [cmd]])
        }

        func review() {
            send(EventType.confirmRequest, ["confirm_id": "same", "cmd_id": "reused", "element_table": .string(table),
                                             "operation": "press #1", "summary": "Check", "countdown_s": 60])
        }

        func wait(_ ready: () -> Bool) async throws {
            for _ in 0..<200 {
                if ready() { return }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try #require(ready())
        }

        var approvals: [Bool] { messages.filter { $0.type == EventType.confirmReply }.compactMap { $0.data["approved"]?.bool } }
    }

    @MainActor @Test func handshakeThenWindowTableThenExactlyOneGoalAndNoMedia() async throws {
        let p = try Peer()
        defer { p.session.stop() }
        #expect(p.messages.map(\.type) == [EventType.sessionCreate])
        try await p.connect()
        #expect(Array(p.messages.prefix(3)).map(\.type) == [EventType.sessionCreate, EventType.axElements, EventType.inputTextAppend])
        #expect(p.messages[1].data["table"]?.string == "l1e1")
        #expect(p.messages[2].data == ["text": "Read task 1"])
        #expect(p.messages[2].session == p.owner)
        p.session.togglePause()
        #expect(p.messages.last?.data["lane_paused"]?.bool == true)
        p.session.togglePause()
        try await p.wait { p.session.progress.stage == .running }
        // The 0.8 s refresh timer may already have appended another table on a
        // slow machine, so find the latest pause state instead of the last
        // message: it must say resumed, sent after the republished table.
        let resumed = try #require(p.messages.lastIndex { $0.data["lane_paused"] != nil })
        #expect(p.messages[resumed].data["lane_paused"]?.bool == false)
        #expect(p.messages[..<resumed].contains { $0.type == EventType.axElements && $0.data["unchanged"]?.bool == true })
        #expect(p.messages.filter { $0.type == EventType.inputTextAppend }.count == 1)
        #expect(p.socket.sentFrames == 0)
    }

    @MainActor @Test func olderOrCrossWiredServerGetsNoControlsOrGoal() throws {
        for tagged in [true, false] {
            let p = try Peer()
            var payload: [String: JSONValue] = ["session": .string(p.owner)]
            if tagged { payload["lane_id"] = "2" }
            p.send(EventType.sessionCreated, payload, tagged: tagged)
            #expect(p.session.progress.stage == .failed)
            #expect(p.messages.map(\.type) == [EventType.sessionCreate])
        }
    }

    @MainActor @Test func eachLaneOwnsItsApprovalAndRejectingOneDoesNotStopAnother() async throws {
        let gate = LaneGate(ids: ["1", "2"])
        let a = try Peer(1, shared: gate), b = try Peer(2, shared: gate)
        defer { a.session.stop(); b.session.stop() }
        try await a.connect()
        try await b.connect()
        a.review()
        b.review()
        try await a.wait { a.session.progress.review != nil && b.session.progress.review != nil }
        a.session.answer(id: "same", approved: false)
        #expect(a.approvals == [false] && a.session.progress.ended)
        #expect(b.approvals.isEmpty && b.session.progress.stage == .confirming)
        b.session.answer(id: "same", approved: true)
        try await b.wait { !b.approvals.isEmpty }
        #expect(b.approvals == [true])
        b.command("type #1 \"different\"")
        #expect(b.session.progress.stage == .failed)
        #expect(!b.messages.contains { $0.type == EventType.commandResults })
    }

    @MainActor @Test func fullAuthorityAnswersEachCheckedReviewItself() async throws {
        let p = try Peer(fullAuthority: true)
        defer { p.session.stop() }
        try await p.connect()
        p.review()
        try await p.wait { !p.approvals.isEmpty }
        #expect(p.approvals == [true] && p.session.progress.review == nil)
        let q = try Peer(2)
        defer { q.session.stop() }
        try await q.connect()
        q.review()
        try await q.wait { q.session.progress.review != nil }
        #expect(q.approvals.isEmpty && q.session.progress.stage == .confirming)
    }

    @MainActor @Test func approvalRechecksContextAndRefusesLateApproval() async throws {
        let p = try Peer()
        try await p.connect()
        p.review()
        try await p.wait { p.session.progress.review != nil }
        p.session.inspectControl = { _, _ in
            LaneWindow.Check(context: ConfirmContext(frontmostApp: "changed"), focus: nil,
                             label: "Review", center: .zero)
        }
        p.session.answer(id: "same", approved: true)
        try await p.wait { p.session.progress.ended }
        p.session.answer(id: "same", approved: true)
        #expect(p.approvals == [false])
    }

    @MainActor @Test func noServerReviewStillRequiresLocalConsentAndStopsAreFinal() async throws {
        let p = try Peer()
        try await p.connect()
        p.session.togglePause()
        p.command()
        #expect(p.session.progress.stage == .paused)
        #expect(p.session.progress.review == nil)
        p.session.togglePause()
        try await p.wait { p.session.progress.review != nil }
        let review = try #require(p.session.progress.review)
        p.gate.stopAll()
        p.session.answer(id: review.id, approved: true)
        p.session.stop()
        p.command()
        #expect(p.session.progress.stage == .stopped)
        #expect(p.session.progress.review == nil)
        #expect(p.approvals.isEmpty)
        #expect(!p.messages.contains { $0.type == EventType.commandResults })
        #expect(p.messages.last?.type == EventType.inputNack)
    }

    @MainActor @Test func anExpiredServerPromptCanNeverBecomeAnApproval() async throws {
        let p = try Peer()
        try await p.connect()
        p.send(EventType.confirmRequest, ["confirm_id": "expired", "cmd_id": "expired", "element_table": .string(p.table),
                                          "operation": "press #1", "summary": "No", "countdown_s": .number(0.000000001)])
        try await p.wait { p.session.progress.ended }
        p.session.answer(id: "expired", approved: true)
        #expect(!p.approvals.contains(true))
        #expect(!p.messages.contains { $0.type == EventType.commandResults })
    }

    @MainActor @Test func validReadOnlyCommandIsAcknowledgedAndReplayedIDStops() async throws {
        let p = try Peer()
        try await p.connect()
        let cmd: JSONValue = ["cmd_id": "done", "line": "say \"hello\"", "frame_seq": 1, "mode": "background"]
        p.send(EventType.commands, ["cmds": [cmd]])
        #expect(p.session.progress.reply == "hello")
        #expect(p.messages.filter { $0.type == EventType.commandResults }.count == 1)
        try await p.wait { p.messages.filter { $0.type == EventType.axElements }.count > 1 }
        p.send(EventType.commands, ["cmds": [cmd]])
        #expect(p.session.progress.stage == .failed)
        #expect(p.messages.filter { $0.type == EventType.commandResults }.count == 1)
    }

    @MainActor @Test func pauseAndResumeAfterWindowLossNeverReleaseDeferredInput() async throws {
        let p = try Peer()
        try await p.connect()
        p.session.togglePause()
        p.review()
        p.session.readWindow = { _ in nil }
        p.session.togglePause()
        try await p.wait { p.session.progress.ended }
        #expect(!p.approvals.contains(true))
        let states = p.messages.filter { $0.type == EventType.clientState }
        #expect(states.count == 1 && states[0].data["lane_paused"]?.bool == true)
    }

    @MainActor @Test func stoppingDoesNotJoinABlockedAXReadOrPublishItsResult() async throws {
        let p = try Peer()
        let release = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        let read = p.session.readWindow
        p.session.readWindow = { allowed in
            started.signal()
            _ = release.wait(timeout: .now() + 2)
            return read(allowed)
        }
        p.send(EventType.sessionCreated, ["session": .string(p.owner), "brain": "test"])
        try await p.wait { started.wait(timeout: .now()) == .success }
        p.gate.stopAll()
        p.session.stop()
        release.signal()
        try await Task.sleep(nanoseconds: 15_000_000)
        #expect(p.session.progress.stage == .stopped)
        #expect(!p.messages.contains { $0.type == EventType.axElements || $0.type == EventType.inputTextAppend })
    }

    @MainActor @Test func unknownLaneEndsOnlyTheReceivingSocket() async throws {
        let p = try Peer()
        try await p.connect()
        p.send(EventType.commands, ["lane_id": "2", "cmds": []])
        #expect(p.session.progress.stage == .failed)
    }
}
