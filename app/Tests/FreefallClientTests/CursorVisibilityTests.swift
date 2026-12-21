import AppKit
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallClient

/// Offscreen only. These tests never create a window or post an input event.
@MainActor
@Suite struct CursorVisibilityTests {
    func makeModel() -> BuddyModel {
        let model = BuddyModel()
        model.automaticCursor = true
        model.statusInBar = true
        model.followPointer = false
        model.advance(pointer: .zero)
        return model
    }

    /// Check the composite, including the trail, speech, glow, ripple and pill.
    func hasPixels(_ model: BuddyModel) throws -> Bool {
        let center = model.confirm == nil ? model.pose.tip : model.confirmationTip ?? model.pose.tip
        let width = 560, height = 420
        let renderer = ImageRenderer(content: OverlayRootView(
            model: model, origin: CGPoint(x: center.x - 280, y: center.y - 150),
            size: CGSize(width: width, height: height)))
        // Draw each frame into an explicitly cleared bitmap. ImageRenderer.cgImage
        // can reuse the last frame's backing pixels for a fully transparent view.
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        return try pixels.withUnsafeMutableBytes { bytes in
            let ctx = try #require(CGContext(data: bytes.baseAddress, width: width, height: height,
                                             bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
            var drew = false
            renderer.render { size, draw in
                drew = size == CGSize(width: width, height: height)
                draw(ctx)
            }
            #expect(drew)
            let count = stride(from: 3, to: bytes.count, by: 4).filter { bytes[$0] != 0 }.count
            print("composite", model.state.rawValue, model.showsPill, model.cursorOpacity, count, "pixels")
            return count > 0
        }
    }

    @Test func theIdleDesktopHasNoCursorOrUnrelatedBubble() throws {
        let m = makeModel()
        m.transcript("do not leave this onscreen")
        for state in [BuddyState.idle, .listening, .thinking, .working, .waiting, .paused, .error, .done] {
            m.set(state: state)
            #expect(!m.showsPill && m.cursorOpacity == 0)
            #expect(try !hasPixels(m))
        }
        m.statusInBar = false
        m.set(state: .listening)
        #expect(m.showsPill && m.cursorOpacity == 0)
    }

    @Test func anActionCanEndBeforeItsFlightWithoutLeavingARippleOrRepeatingIt() throws {
        let m = makeModel()
        m.set(state: .working)
        var landed = 0
        m.fly(to: CGPoint(x: 320, y: 100)) { landed += 1 }
        m.pillRect = CGRect(x: 12, y: 12, width: 90, height: 40)
        #expect(m.cursorOpacity == 1 && m.showsPill && m.interactivePillRect != nil)
        #expect(try hasPixels(m))
        m.set(state: .done)
        #expect(m.interactivePillRect == nil)
        let now = BuddyModel.now
        m.advance(pointer: .zero, now: now + 0.25)
        #expect(try !hasPixels(m))
        m.advance(pointer: .zero, now: now + 3)
        #expect(landed == 1)
        #expect(try !hasPixels(m))
        m.set(state: .working)
        #expect(m.cursorOpacity == 0)
    }

    @Test func guideExpiresAndCancellingItNeverErasesUnrelatedInk() {
        let m = makeModel()
        let p = CGPoint(x: 100, y: 90)
        m.point(to: p)
        #expect(m.cursorOpacity == 1)
        m.advance(pointer: .zero, now: BuddyModel.now + 8)
        #expect(m.cursorOpacity == 0)
        let fresh = makeModel()
        fresh.draw(.init(shape: "circle", rect: .zero, color: .blue, until: BuddyModel.now + 10))
        fresh.point(to: p)
        fresh.set(state: .paused)
        #expect(fresh.cursorOpacity == 0 && fresh.ink.count == 1)
        fresh.point(to: p)
        fresh.clearInk()
        #expect(fresh.cursorOpacity == 0 && fresh.ink.isEmpty)
        if !Theme.Motion.reduce {
            fresh.trace([p, .zero], duration: 1)
            #expect(fresh.cursorOpacity == 1)
            fresh.showError("stopped")
            #expect(fresh.cursorOpacity == 0)
        }
    }

    @Test func approvalWorksWithCursorOffAndDoesNotRevealIt() throws {
        let m = makeModel()
        var answers: [Bool] = []
        m.onConfirm = { _, answer in answers.append(answer) }
        for enabled in [true, false] {
            m.visible = enabled
            m.indicateAction()
            #expect((m.cursorOpacity > 0) == enabled)
            m.requestConfirm(id: "test", summary: "Confirm", countdown: 20)
            #expect(m.showsPill && m.cursorOpacity == 0)
            #expect(try hasPixels(m))
            m.pillRect = CGRect(x: 12, y: 12, width: 120, height: 80)
            #expect(m.interactivePillRect != nil)
            m.answerConfirm(enabled)
            #expect(m.interactivePillRect == nil)
            #expect(!m.showsPill && m.cursorOpacity == 0)
            #expect(try !hasPixels(m))
        }
        #expect(answers == [true, false])
    }

    @Test func oldTaskUpdatesDoNotHideANewTargetAndStopIsImmediate() {
        let m = makeModel()
        let session = ClientSession(config: SessionConfig(), overlay: OverlayController(model: m))
        session.captureStarter = {}
        func event(_ id: String, _ state: String) {
            session.handle(Envelope(type: EventType.taskUpdated, ts: 0,
                                    data: ["task_id": .string(id), "state": .string(state)]))
        }
        event("now", "active")
        m.set(state: .working)
        m.indicateAction()
        event("previous", "done")
        #expect(m.cursorOpacity == 1 && m.state == .working)
        event("now", "stopped")
        #expect(m.cursorOpacity == 0)
        m.point(to: .zero)
        session.userStop()
        #expect(m.cursorOpacity == 0)
    }

    @Test func failureDetailsExplainUncertaintyAndKeepOriginalDiagnostics() {
        let failure = ErrorEvent(code: "unverified", message: "Task ended without verification")
        Lang.$override.withValue(.chinese) {
            #expect(ClientSession.failureText(failure).contains("避免重复执行"))
            #expect(ClientSession.failureText(ErrorEvent(code: "drawing_interrupted", message: "Stopped")).contains("留下的笔画"))
            #expect(ClientSession.failureText(ErrorEvent(code: "drawing_unavailable", message: "Stopped")).contains("选中画笔"))
            #expect(ClientSession.failureText(ErrorEvent(code: "stuck", message: "Stopped")).contains("重复操作"))
        }
        Lang.$override.withValue(.english) {
            #expect(ClientSession.failureText(failure) == failure.message)
        }
    }

    @Test func rehearsalDoesNotShowAPhantomClick() {
        let m = makeModel()
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.captureEnabled = false
        let session = ClientSession(config: cfg, overlay: OverlayController(model: m))
        session.latest = Mapping(shotW: 640, shotH: 480,
                                 display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 640, heightPt: 480, scale: 1))
        session.queue = [WireCommand(cmdID: "c", line: "click 100 50", mode: "dry-run")]
        session.pump()
        #expect(m.state == .working && m.cursorOpacity == 0)
        session.userStop()
    }
}
