import AppKit
import Testing
@testable import FreefallClient
@testable import FreefallCore

@Suite @MainActor struct LaneOverlayTests {
    @Test func threeIndependentPointersDoNotChangeTheOrdinaryPoseOrInterceptClicks() throws {
        let model = BuddyModel()
        model.followPointer = false
        model.automaticCursor = true
        let original = model.pose
        let group = UUID()
        for n in 1...3 {
            let process = ProcessIdentity(pid: Int32(20 + n), startSec: 4, startUsec: 3)
            let id = LaneWindowID(process: process, number: UInt32(40 + n), app: "App\(n)", title: "private")
            let lane = try #require(LaneIdentity(number: n, group: group, window: id))
            model.moveLane(lane, to: CGPoint(x: -150 + n, y: 40))
            model.moveLane(lane, to: CGPoint(x: 700 + n, y: 280))
        }
        #expect(model.laneCursors.count == 3)
        #expect(Set(model.laneCursors.values.map(\.colour)).count == 3)
        #expect(model.laneCursors["2"]?.label == "App2")
        #expect(model.pose == original && model.interactivePillRect == nil)
        model.hideLane("2", fade: true)
        model.advance(pointer: .zero, now: BuddyModel.now + 2)
        #expect(Set(model.laneCursors.keys) == ["1", "3"])
        model.clearLanes()
        #expect(model.laneCursors.isEmpty)
        #expect(model.interactivePillRect == nil)
    }

    @Test func laneCommandsCannotEnterAnOrdinarySession() {
        var config = SessionConfig()
        config.mode = .dryRun
        config.captureEnabled = false
        let normal = ClientSession(config: config)
        let data: JSONValue = ["lane_id": "1", "cmds": [["cmd_id": "x", "line": "wait 500", "mode": "dry-run"]]]
        normal.handle(Envelope(type: EventType.commands, ts: 0, data: data))
        #expect(normal.inFlight == nil && normal.queue.isEmpty)
        normal.close()
    }
}
