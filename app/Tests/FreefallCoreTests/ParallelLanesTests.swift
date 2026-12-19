import Foundation
import Testing
@testable import FreefallCore

@Suite struct ParallelLanesTests {
    func window(_ pid: Int32, number: UInt32 = 81, app: String = "Notes") -> LaneWindowID {
        LaneWindowID(process: ProcessIdentity(pid: pid, startSec: 10, startUsec: 20),
                     number: number, app: app, title: "Private document")
    }

    func lane(_ n: Int = 1) throws -> LaneIdentity {
        try #require(LaneIdentity(number: n, group: UUID(), window: window(Int32(20 + n))))
    }

    @Test func splitOnlyIndependentGoalsAndPreserveQuotedText() {
        #expect(LanePlan.split("一边在浏览器查竞品价格，一边在 Excel 整理数据，同时在文档里起草摘要") ==
                ["在浏览器查竞品价格", "在 Excel 整理数据", "在文档里起草摘要"])
        #expect(LanePlan.split("一边看邮件一边读表格") == ["看邮件", "读表格"])
        #expect(LanePlan.split("Search in Maps, while checking Notes") == ["Search in Maps", "checking Notes"])
        #expect(LanePlan.split("一边查“开会，同时休息”，一边看表格") == ["查“开会，同时休息”", "看表格"])
        #expect(LanePlan.split("输入“一边阅读，一边等待”") == nil)
        #expect(LanePlan.split("整理表格，然后再打开地图") == nil)
        #expect(LanePlan.split("一边查价格，一边把查到的价格填入文档") == nil)
        #expect(LanePlan.split("一边看 A，一边看 B，同时看 C，同时看 D") == nil)
        let needsEdit = "一边查价格，一边把查到的价格填入文档"
        #expect(LanePlan.allocation(needsEdit) == [needsEdit, ""])
        #expect(!LanePlan.validGoal(needsEdit))
        #expect(LanePlan.allocation("输入“一边阅读，一边等待”") == nil)
    }

    @Test func orderedWorkflowsAreNotParallelLanes() {
        for text in ["先算总价，同时拟标题，再把两者写进 Word", "首先查价格，同时整理表格，然后把结果写进文档",
                     "帮我先打开地图，同时打开备忘录，最后把路线记下来", "First check prices, while drafting a title, then put both in a note"] {
            #expect(LanePlan.ordered(text), "\(text)")
            #expect(LanePlan.allocation(text) == nil && LanePlan.split(text) == nil, "\(text)")
        }
        // Independent clauses, a lone "first" and quoted wording still split.
        #expect(LanePlan.split("一边在浏览器查竞品价格，一边在 Excel 整理数据，同时在文档里起草摘要")?.count == 3)
        #expect(LanePlan.split("先看邮件，同时读表格") == ["先看邮件", "读表格"])
        #expect(LanePlan.split("一边输入“先吃饭，然后看电影”，一边看表格") == ["输入“先吃饭，然后看电影”", "看表格"])
        let needsEdit = "一边查价格，一边把查到的价格填入文档"
        #expect(!LanePlan.ordered(needsEdit) && LanePlan.allocation(needsEdit) == [needsEdit, ""])
    }

    @Test func enforceDistinctWindowsAndProcessesAndMaximumThree() {
        let a = window(11), b = window(12, number: 82), c = window(13, number: 83)
        #expect(LanePlan.valid(windows: [a, b, c], goals: ["a", "b", "c"]))
        #expect(!LanePlan.valid(windows: [a], goals: ["a"]))
        #expect(!LanePlan.valid(windows: [a, window(11, number: 82)], goals: ["a", "b"]))
        #expect(!LanePlan.valid(windows: [a, window(12)], goals: ["a", "b"]))
        #expect(!LanePlan.valid(windows: [a, b, c, window(14, number: 84)], goals: ["a", "b", "c", "d"]))
        #expect(!LanePlan.valid(windows: [a, b], goals: ["a", " "]))
        #expect(!LanePlan.valid(windows: [a, b], goals: ["a", " a "]))
        #expect(!LanePlan.valid(windows: [a, b], goals: ["a", "Use the clipboard"]))
        #expect(LanePlan.validGoal(String(repeating: "🍎", count: 1800)))
        #expect(!LanePlan.validGoal(String(repeating: "🍎", count: 1801)))
        #expect(!LanePlan.validGoal(String(repeating: "e\u{0301}", count: 901)))
        #expect(!LanePlan.valid(windows: [a, b], goals: ["a", "发给\u{202E}他"]))
        #expect(LaneIdentity(number: 4, group: UUID(), window: a) == nil)
        #expect(LaneIdentity(number: 2, group: UUID(), window: window(2, app: "X\nY")) == nil)
        #expect(LaneIdentity(number: 2, group: UUID(), window: window(2, app: "X\u{2028}Y")) == nil)
        #expect(LaneIdentity(number: 2, group: UUID(), window: window(2, app: String(repeating: "A", count: 81))) == nil)
        let recycled = LaneWindowID(process: ProcessIdentity(pid: 11, startSec: 11, startUsec: 20),
                                    number: 81, app: a.app, title: a.title)
        #expect(a.id != recycled.id)
    }

    @Test func laneProtocolCreateAndPauseCarryNoPixelsPointerOrTitle() throws {
        let route = try lane()
        let body = try JSONValue.from(route.create)
        #expect(body["capture"]?.string == "app")
        #expect(body["mode"]?.string == "background")
        #expect(body["platform"]?.string == "macos")
        #expect(body["capabilities"]?.array == ["ax.elements"])
        #expect(body["app_notes"]?.bool == false)
        #expect(body["drive_consent"]?.bool == false)
        #expect(body["confirmations"]?.bool == true)
        #expect(body["target_app"]?.string == "Notes")
        #expect(body["lane_window"]?.string == "21-81-10-20")
        #expect(body["lane_group"]?.string == route.group.uuidString.lowercased())
        #expect(body["lane_label"]?.string == "Notes")
        #expect(body["lane_color"]?.string == route.hex)
        #expect(body["lane_id"]?.string == "1")
        #expect(body["displays"]?.array == [])
        let message = try Envelope(type: EventType.sessionCreate, ts: 0, data: body).encoded()
        #expect(!message.contains("Private document"))
        let ordinary = try JSONValue.from(SessionCreate(displays: [], mode: .background, inputBackend: "ax+pid"))
        #expect(!LaneIdentity.tagged(ordinary))
        #expect(LaneIdentity.tagged(["cmds": [["lane_id": "1"]]]))
        let pause = try JSONValue.from(LaneIdentity.state(paused: true))
        #expect(pause["lane_paused"]?.bool == true)
        #expect(pause["pointer"] == ["x": 0, "y": 0])
        #expect(pause["ax_focus"] == nil)
        #expect(pause["frontmost_app"] == nil)
    }

    @Test func laneProtocolRequiresMatchingEchoSessionAndEventMetadata() throws {
        let route = try lane()
        var tags: JSONValue = ["session": "s1", "lane_id": "1", "lane_label": "Notes", "lane_color": .string(route.hex)]
        var event = Envelope(type: EventType.sessionCreated, session: "s1", ts: 0, data: tags)
        #expect(route.accepts(event, session: nil))
        #expect(!route.accepts(event, session: "s1"))
        event.data = ["session": "s1"]
        #expect(!route.accepts(event, session: nil))
        for kind in [EventType.commands, EventType.confirmRequest, EventType.taskUpdated, EventType.inkDraw] {
            event = Envelope(type: kind, session: "s1", ts: 0, data: tags)
            #expect(route.accepts(event, session: "s1"))
            #expect(!route.accepts(event, session: "s2"))
            for key in ["lane_id", "lane_label", "lane_color", "lane_group", "lane_window"] {
                var fields = try #require(tags.object)
                fields[key] = "other"
                event.data = .object(fields)
                #expect(!route.accepts(event, session: "s1"))
                fields[key] = nil
                if !["lane_group", "lane_window"].contains(key) {
                    event.data = .object(fields)
                    #expect(!route.accepts(event, session: "s1"))
                }
            }
        }
        tags = ["task_id": 2, "state": "active", "lane_id": "1", "lane_label": "Notes", "lane_color": .string(route.hex)]
        let task = try tags.decode(TaskUpdated.self)
        #expect(task.lane_id == "1" && task.lane_color == route.hex && task.lane_label == "Notes")
        #expect(task.task_id == "2")
    }

    @Test func laneProtocolNeverAllowsPhysicalFallbackOrForeignTable() throws {
        let owner = try lane()
        let ref = WireCommand.ElementRef(table: "l1e1", n: 3)
        var wire = WireCommand(cmdID: "c", line: "press #3", frameSeq: 1, mode: "background", element: ref, axOnly: true)
        #expect(owner.command(wire) == .pressElement(n: 3))
        wire.target = .init(x: 2, y: 3)
        #expect(owner.command(wire) == nil)
        wire.target = nil
        wire.image = .init(png: "untrusted")
        #expect(owner.command(wire) == nil)
        wire.image = nil
        wire.line = "click #3"
        #expect(owner.command(wire) == nil)
        wire.line = "type #3 \"hello\""
        #expect(owner.command(wire) == .typeElement(n: 3, text: "hello"))
        wire.ax_only = false
        #expect(owner.command(wire) == nil)
        wire.ax_only = true
        wire.mode = "drive"
        #expect(owner.command(wire) == nil)
        wire.mode = "background"
        wire.element = .init(table: "l2e1", n: 3)
        #expect(owner.command(wire) == nil)
        wire.element = .init(table: "l1e1", n: 4)
        #expect(owner.command(wire) == nil)
        wire.element = ref
        wire.line = "point #3 \"here\""
        #expect(owner.command(wire) == .pointElement(n: 3, label: "here"))
        wire.element = nil
        for line in ["hold mouse", "hold shift", "drag 0 0 9 9", "click 2 6", "type \"secret\"",
                     "copy 1 2 3 4", "press cmd+v", "open \"Safari\"", "focus #3", "point 3 4", "press #3"] {
            wire.line = line
            #expect(owner.command(wire) == nil, "\(line)")
        }
        wire.line = "wait 100"
        #expect(owner.command(wire) == .wait(ms: 100))
    }

    @Test func laneProtocolUsesCanonicalVerbsAndExactEchoBytes() throws {
        #expect(LaneIdentity.parseCommand("box 1") == nil)
        #expect(LaneIdentity.parseCommand("click #3") == nil)
        #expect(LaneIdentity.parseCommand("1. press #3") == nil)
        let identity = window(11, app: "Caf\u{00e9}")
        let owner = try #require(LaneIdentity(number: 1, group: UUID(), window: identity))
        let data: JSONValue = ["session": "s", "lane_id": "1", "lane_label": "Cafe\u{0301}", "lane_color": .string(owner.hex)]
        let created = Envelope(type: EventType.sessionCreated, session: "s", ts: 0, data: data)
        #expect(!owner.accepts(created, session: nil))
    }

    @Test func laneTablesAreIsolatedMonotonicAndDoNotLeakValues() throws {
        var first = ElementTableStore<Int>(namespace: "l1")
        var second = ElementTableStore<Int>(namespace: "l2")
        let a = first.add([]), b = second.add([])
        #expect(a != b)
        var sequence = LaneTableSequence()
        var entry = AXElementInfo(role: "AXButton", title: "Find", x: 1, y: 2, w: 3, h: 4, n: 1)
        let update = sequence.publish(table: a, size: [12, 12], entries: [entry], truncated: false)
        let message = try #require(update)
        #expect(message.frame_seq == 1 && message.elements == [entry])
        let nextUpdate = sequence.publish(table: a, size: [12, 12], entries: [entry], truncated: false)
        let heartbeat = try #require(nextUpdate)
        #expect(heartbeat.frame_seq == 2 && heartbeat.unchanged == true && heartbeat.elements == nil)
        var cmd = WireCommand(cmdID: "x", line: "press #1", frameSeq: 1, element: .init(table: a, n: 1))
        #expect(sequence.accepts(cmd))
        cmd.frame_seq = 3
        #expect(!sequence.accepts(cmd))
        let next = first.add([])
        _ = sequence.publish(table: next, size: [12, 12], entries: [entry], truncated: false)
        #expect(!sequence.accepts(cmd))
        cmd.element = .init(table: next, n: 1)
        #expect(sequence.accepts(cmd))
        cmd.frame_seq = 2
        #expect(!sequence.accepts(cmd))
        entry.value = "private"
        let rejected = sequence.publish(table: next, size: [12, 12], entries: [entry], truncated: false)
        #expect(rejected == nil)
        #expect(sequence.seq == 3)
    }

    @Test func secureFieldsAndClipboardControlsAreExcluded() {
        for name in ["登录密码", "密碼", "one-time code", "Password", "userPassword", "copyButton", "Paste", "剪貼簿", "验证码"] {
            #expect(!LaneControlPolicy.allowed(fields: ["field", name]), "\(name)")
        }
        #expect(LaneControlPolicy.allowed(fields: ["Search", "query"]))
        #expect(!LaneControlPolicy.actionable("AXLink"))
        #expect(!LaneControlPolicy.actionable("AXSecureTextField"))
        #expect(!LaneControlPolicy.actionable("AXMenuItem"))
        #expect(LaneControlPolicy.actionable("AXButton"))
    }

    @Test func pauseCannotReviveOldWorkOrAnotherLane() throws {
        let gate = LaneGate(ids: ["1", "2", "3"])
        let a = try #require(gate.ticket("1")), b = try #require(gate.ticket("2"))
        #expect(gate.pause("1"))
        #expect(!gate.accepts(a))
        #expect(gate.accepts(b))
        #expect(gate.resume("1"))
        #expect(!gate.accepts(a))
        let next = try #require(gate.ticket("1"))
        #expect(gate.accepts(next))
        gate.stop("1")
        #expect(!gate.resume("1"))
        #expect(!gate.accepts(next))
        #expect(gate.accepts(b))
        #expect(gate.pause("3"))
        gate.stopAll()
        #expect(!gate.accepts(b))
        #expect(!gate.resume("3"))
        #expect(gate.ticket("2") == nil)
    }

    @Test func secondEscapeCancelsQueuedWorkersWithoutWaitingForAX() throws {
        let gate = LaneGate(ids: ["1", "2", "3"])
        let tickets = try ["1", "2", "3"].map { try #require(gate.ticket($0)) }
        var arbiter = InputArbiter()
        let first = ObservedInput(kind: .keyDown, keyCode: 53, userData: 0, time: 4)
        var second = first
        second.time = 4.3
        let single = arbiter.observe(first, agentBusy: false)
        #expect(single == .ignore)
        if arbiter.observe(second, agentBusy: false) == .killAll { gate.stopAll() }
        #expect(tickets.allSatisfy { !gate.accepts($0) })
    }
}
