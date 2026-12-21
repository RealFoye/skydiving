import Foundation
import Testing
@testable import FreefallCore

@Suite struct CanvasIdentityTests {
    let process = ProcessIdentity(pid: 23, startSec: 71, startUsec: 5)

    @Test func sameProcessIsNotEnough() {
        let a = CanvasIdentity(process: process, document: "file:///a", title: "Board")
        let b = CanvasIdentity(process: process, document: "file:///b", title: "Board")
        let changed = CanvasIdentity(process: process, document: "file:///a", title: "Board *")
        let recycled = ProcessIdentity(pid: 23, startSec: 75, startUsec: 5)
        #expect(a.matches(changed, sameWindow: true))
        #expect(!a.matches(b, sameWindow: true))
        #expect(!a.matches(a, sameWindow: false))
        #expect(!a.matches(CanvasIdentity(process: recycled, document: "file:///a", title: "Board"), sameWindow: true))
        #expect(!a.matches(CanvasIdentity(process: process, document: nil, title: "Board"), sameWindow: true))
    }

    @Test func unsavedCanvasTitleAllowsOnlyTheEditIndicator() {
        let a = CanvasIdentity(process: process, document: nil, title: "未标题-1 @ 100%")
        for title in ["未标题-1 @ 100% *", "未标题-1 @ 100% — 已编辑", "未标题-1 @ 100% — Edited"] {
            #expect(a.matches(CanvasIdentity(process: process, document: nil, title: title), sameWindow: true))
        }
        #expect(!a.matches(CanvasIdentity(process: process, document: nil, title: "未标题-2 @ 100%"), sameWindow: true))
    }

    @Test func midPathExcursionOnOffsetDisplayIsRefused() {
        let display = DisplayGeometry(id: 1, x: -400, y: 0, widthPt: 400, heightPt: 300, scale: 2)
        let map = Mapping(shotW: 400, shotH: 300, display: display)
        let box = CGRect(x: -375, y: 20, width: 300, height: 230)
        let inside = Command.drag(x1: 50, y1: 30, x2: 180, y2: 220)
        let outside = Command.stroke(points: [.init(x: 50, y: 30), .init(x: 390, y: 50), .init(x: 180, y: 220)])
        #expect(CanvasIdentity.path(inside, mapping: map, inside: box)?.count == 2)
        #expect(CanvasIdentity.path(outside, mapping: map, inside: box) == nil)
        #expect(CanvasIdentity.path(inside, mapping: nil, inside: box) == nil)
    }
}
