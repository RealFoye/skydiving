import Foundation
import Testing
@testable import FreefallCore

/// A pen stroke is one `drag` line with the whole polyline. The client draws
/// it in one go, so a slow planner can never cut a stroke short.
@Suite struct StrokeTests {
    let mapping = Mapping(shotW: 1512, shotH: 982, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1512, heightPt: 982, scale: 1))

    func parse(_ s: String) -> Command? { CommandParser.parse(s, width: 1512, height: 982)?.command }

    @Test func twoPointsStayAStraightDrag() {
        #expect(parse("drag 1 2 3 4") == .drag(x1: 1, y1: 2, x2: 3, y2: 4))
    }

    @Test func morePointsAreOneStroke() {
        let c = parse("drag 10 10 50 20 90 40")
        #expect(c == .stroke(points: [PathPoint(x: 10, y: 10), PathPoint(x: 50, y: 20), PathPoint(x: 90, y: 40)]))
        #expect(c?.verb == "drag")
        #expect(c?.isMutating == true)
        #expect(c?.point?.x == 10 && c?.point?.y == 10)
    }

    @Test func badStrokesAreRejected() {
        #expect(parse("drag 10 10 50 20 90") == nil)  // an odd count
        #expect(parse("drag 10 10 50 20 9000 40") == nil)  // outside the screenshot
        let tooMany = (0...CommandParser.maxPathPoints).map { "\($0) \($0)" }.joined(separator: " ")
        #expect(parse("drag " + tooMany) == nil)
    }

    @Test func aStrokeIsDownEveryPointUp() throws {
        var held = HeldState()
        let evs = try EventPlanner.plan(.stroke(points: [PathPoint(x: 100, y: 100), PathPoint(x: 130, y: 100), PathPoint(x: 130, y: 160)]),
                                        mapping: mapping, held: &held)
        let kinds = evs.map(\.kind).filter { $0 != .sleep }
        #expect(kinds.first == .mouseMove)
        #expect(kinds[1] == .mouseDown)
        #expect(kinds.last == .mouseUp)
        #expect(kinds.filter { $0 == .mouseDown }.count == 1)
        #expect(kinds.filter { $0 == .mouseUp }.count == 1)
        let drags = evs.filter { $0.kind == .mouseDrag }
        // 30 + 60 points of path, a drag event every 3 points or less.
        #expect(drags.count >= 30)
        let a = mapping.toGlobal(100, 100), b = mapping.toGlobal(130, 100), c = mapping.toGlobal(130, 160)
        #expect(abs((drags.last?.x ?? 0) - c.x) < 0.01 && abs((drags.last?.y ?? 0) - c.y) < 0.01)
        // Every drag event lies on the polyline.
        for d in drags {
            let x = d.x ?? -1, y = d.y ?? -1
            let onFirst = abs(y - a.y) < 0.01 && x >= a.x - 0.01 && x <= b.x + 0.01
            let onSecond = abs(x - b.x) < 0.01 && y >= b.y - 0.01 && y <= c.y + 0.01
            #expect(onFirst || onSecond)
        }
        #expect(held.isEmpty)  // the button is up again when the stroke ends
    }

    @Test func aLongStrokeStaysBounded() throws {
        var held = HeldState()
        let zigzag = (0..<CommandParser.maxPathPoints).map { PathPoint(x: $0 % 2 == 0 ? 0 : 1500, y: $0 * 4) }
        let evs = try EventPlanner.plan(.stroke(points: zigzag), mapping: mapping, held: &held)
        #expect(evs.filter { $0.kind == .mouseDrag }.count <= EventPlanner.strokeMaxEvents + zigzag.count)
    }
}
