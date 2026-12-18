import AppKit
import CoreGraphics
import Foundation
import FreefallCore
@testable import FreefallClient
import Testing

@Suite("v22 Mac safety binding, on-demand capture, and Vision OCR")
struct V22ClientTests {
    @Test("ConfirmBindingGuard allows matching context and rejects shifted app or focus")
    func confirmBindingGuard() {
        var guardState = ConfirmBindingGuard()
        let base = ConfirmContext(frontmostApp: "Notes", focusRole: "AXButton", focusTitle: "Send", focusContext: "Draft")
        guardState.bind(cmdID: "c_1", context: base)
        #expect(guardState.verifyAndConsume(cmdID: "c_1", current: base) == nil)
        // One-shot consumption: second check has no binding.
        #expect(guardState.verifyAndConsume(cmdID: "c_1", current: ConfirmContext(frontmostApp: "Other")) == nil)

        guardState.bind(cmdID: "c_2", context: base)
        let appShift = guardState.verifyAndConsume(cmdID: "c_2", current: ConfirmContext(frontmostApp: "WeChat", focusRole: "AXButton", focusTitle: "Send", focusContext: "Draft"))
        #expect(appShift?.hasPrefix("confirm_stale:") == true)

        guardState.bind(cmdID: "c_3", context: base)
        let titleShift = guardState.verifyAndConsume(cmdID: "c_3", current: ConfirmContext(frontmostApp: "Notes", focusRole: "AXButton", focusTitle: "Delete All", focusContext: "Draft"))
        #expect(titleShift?.hasPrefix("confirm_stale:") == true)
    }

    @Test("ClientSession invalidates confirmed command when target context changes before execution")
    func clientSessionRejectsShiftedConfirmContext() {
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.captureEnabled = false
        cfg.inputTap = false
        cfg.autoConfirm = true
        let session = ClientSession(config: cfg)

        var activeContext = ConfirmContext(frontmostApp: "Notes", focusRole: "AXButton", focusTitle: "Send")
        session.confirmContextProvider = { activeContext }

        var outcomes: [(WireCommand, ExecOutcome)] = []
        session.events.commandDone = { cmd, out in outcomes.append((cmd, out)) }

        // 1. User approves confirmation while Notes is active.
        session.confirm(ConfirmRequest(confirmID: "cf_1", cmdID: "c_000000000001", summary: "Send", countdown: 10))
        // 2. Active app changes before the command arrives.
        activeContext = ConfirmContext(frontmostApp: "WeChat", focusRole: "AXButton", focusTitle: "Send")
        let cmd = WireCommand(cmdID: "c_000000000001", line: "click 100 100", frameSeq: nil, mode: "dry-run")
        session.queue.append(cmd)
        session.pump()

        #expect(outcomes.count == 1)
        #expect(outcomes[0].1.ok == false)
        #expect(outcomes[0].1.error?.hasPrefix("confirm_stale:") == true)
    }

    @Test("On-demand capture stays off while idle, starts on task/Live, and pauses on completion")
    func onDemandCaptureLifecycle() throws {
        var cfg = SessionConfig()
        cfg.captureEnabled = true
        cfg.captureOnDemand = true
        cfg.idleCaptureGrace = 0
        cfg.inputTap = false
        let session = ClientSession(config: cfg)

        var starts = 0
        var stops = 0
        session.captureStarter = { starts += 1 }
        session.captureStopper = { stops += 1 }

        // Connecting while idle does not start capture.
        session.opened()
        #expect(starts == 0 && !session.captureActive)

        // Starting a text task turns capture on immediately.
        session.sendText("检查窗口")
        #expect(starts == 1 && session.captureActive)

        // Brain marks task active, then done + Listening -> capture pauses cleanly.
        let activeEnv = Envelope(type: EventType.taskUpdated, ts: 1, data: try JSONValue.from(TaskUpdated(taskID: "1", state: "active", title: "检查窗口")))
        session.handle(activeEnv)
        #expect(stops == 0 && session.captureActive)

        let doneEnv = Envelope(type: EventType.taskUpdated, ts: 2, data: try JSONValue.from(TaskUpdated(taskID: "1", state: "done", title: "检查窗口")))
        session.handle(doneEnv)
        let idleEnv = Envelope(type: EventType.labelUpdated, ts: 2.1, data: try JSONValue.from(LabelUpdated(label: "Listening")))
        session.handle(idleEnv)
        #expect(stops == 1 && !session.captureActive)

        // Live session starts capture and keeps it active until Live turns off.
        session.startLive(provider: "fake:live")
        #expect(starts == 2 && session.captureActive)
        let liveOn = Envelope(type: EventType.liveState, ts: 3, data: .object(["on": .bool(true), "provider": .string("fake:live"), "fps": .number(1)]))
        session.handle(liveOn)
        #expect(stops == 1 && session.captureActive)
        let liveOff = Envelope(type: EventType.liveState, ts: 4, data: .object(["on": .bool(false), "provider": .string("fake:live")]))
        session.handle(liveOff)
        #expect(stops == 2 && !session.captureActive)

        session.close()
    }

    @Test("ScreenOCR reads synthetic Chinese/English bitmap and excludes secure password rects")
    func screenOCRReadsAndRedactsSecureRects() throws {
        let width = 600, height = 300
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        let ctx = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 34, weight: .semibold),
            .foregroundColor: NSColor.black,
        ]
        // NSGraphicsContext origin is bottom-left: y=210 draws near top (pixel y ~ 40-90), y=40 draws near bottom (pixel y ~ 210-260).
        NSAttributedString(string: "Search 春游通知", attributes: attrs).draw(at: NSPoint(x: 40, y: 210))
        NSAttributedString(string: "TOPSECRET99", attributes: attrs).draw(at: NSPoint(x: 40, y: 40))
        NSGraphicsContext.restoreGraphicsState()

        let cgImage = try #require(rep.cgImage)
        // Mark the bottom text region (top-left pixel coordinates) as a secure password field.
        let secureRect = CGRect(x: 20, y: 190, width: 400, height: 95)
        let results = ScreenOCR.recognize(image: cgImage, excludingSecureRects: [secureRect])
        let joined = results.compactMap(\.title).joined(separator: " ")

        #expect(results.allSatisfy { $0.role == "OCRText" })
        #expect(joined.contains("Search") || joined.contains("春游"))
        #expect(!joined.contains("TOPSECRET"))

        // Window-scoped OCR: restrict to top half only; text in bottom half must be excluded even without secure rects.
        let topWindow = CGRect(x: 0, y: 0, width: width, height: 150)
        let scoped = ScreenOCR.recognize(image: cgImage, excludingSecureRects: [], allowedRects: [topWindow])
        let scopedText = scoped.compactMap(\.title).joined(separator: " ")
        #expect(scopedText.contains("Search") || scopedText.contains("春游"))
        #expect(!scopedText.contains("TOPSECRET"))
        #expect(ScreenOCR.recognize(image: cgImage, excludingSecureRects: [], allowedRects: []).isEmpty)
    }

    @Test("On-demand capture restart keeps frame sequence monotonic and waits for first fresh frame")
    func onDemandRestartPreservesMonotonicSeqAndWaitsForFreshFrame() throws {
        var cfg = SessionConfig()
        cfg.captureEnabled = true
        cfg.captureOnDemand = true
        cfg.idleCaptureGrace = 0
        cfg.inputTap = false
        let session = ClientSession(config: cfg)

        let display = DisplayGeometry(id: CGMainDisplayID(), x: 0, y: 0, widthPt: 640, heightPt: 400, scale: 1)
        let dummyJPEG = Data([0xFF, 0xD8, 0xFF, 0xD9])
        var sentOrder: [String] = []
        var sentSeqs: [UInt32] = []
        session.onSendMedia = { media in
            sentSeqs.append(media.seq)
            sentOrder.append("frame:\(media.seq)")
        }
        session.onSendEvent = { kind, _ in
            if kind == EventType.inputTextAppend {
                sentOrder.append("text")
            }
        }
        session.captureStarter = {}
        session.captureStopper = {}

        // Task 1 produces frame seq=100, then finishes and pauses capture.
        session.opened()
        session.sendText("第一轮任务")
        let activeEnv = Envelope(type: EventType.taskUpdated, ts: 1, data: try JSONValue.from(TaskUpdated(taskID: "1", state: "active", title: "第一轮任务")))
        session.handle(activeEnv)
        session.sendFrame(CapturedFrame(jpeg: dummyJPEG, seq: 100, ts: 1.5, width: 640, height: 400, display: display))
        let doneEnv = Envelope(type: EventType.taskUpdated, ts: 2, data: try JSONValue.from(TaskUpdated(taskID: "1", state: "done", title: "第一轮任务")))
        session.handle(doneEnv)
        let idleEnv = Envelope(type: EventType.labelUpdated, ts: 2.1, data: try JSONValue.from(LabelUpdated(label: "Listening")))
        session.handle(idleEnv)
        #expect(!session.captureActive)

        sentOrder.removeAll()
        // Task 2 starts after idle pause: input.text.append must wait for the fresh frame.
        session.sendText("第二轮任务")
        #expect(session.captureActive)
        #expect(sentOrder.isEmpty)

        // New ScreenCapturer instance emits seq=1 -> normalized to 101, then deferred text flushes right after.
        session.sendFrame(CapturedFrame(jpeg: dummyJPEG, seq: 1, ts: 3, width: 640, height: 400, display: display))
        #expect(sentSeqs == [100, 101])
        #expect(sentOrder == ["frame:101", "text"])
        session.close()
    }

    @Test("Three-point confirm binding denies approval when target shifts while prompt is open")
    func confirmDeniesApprovalWhenWindowShiftsBeforeClick() {
        var cfg = SessionConfig()
        cfg.mode = .dryRun
        cfg.captureEnabled = false
        cfg.inputTap = false
        let session = ClientSession(config: cfg)

        var activeContext = ConfirmContext(frontmostApp: "Notes", focusRole: "AXButton", focusTitle: "Send")
        session.confirmContextProvider = { activeContext }

        var replies: [(String, Bool)] = []
        session.onSendEvent = { kind, data in
            if kind == EventType.confirmReply, case .object(let o) = data,
               case .string(let id) = o["confirm_id"], case .bool(let ok) = o["approved"] {
                replies.append((id, ok))
            }
        }

        // Prompt arrives while Notes is frontmost; user switches to WeChat before clicking Approve.
        session.confirmGuard.propose(confirmID: "cf_shift", cmdID: "c_shift", context: activeContext)
        activeContext = ConfirmContext(frontmostApp: "WeChat", focusRole: "AXButton", focusTitle: "Send")
        session.replyConfirm(id: "cf_shift", approved: true)
        #expect(replies.count == 1)
        #expect(replies[0].0 == "cf_shift" && replies[0].1 == false)

        // Memory clear sends clear_paths=true while ordinary disable omits clear_paths.
        var memoryPayloads: [JSONValue] = []
        session.onSendEvent = { kind, data in
            if kind == EventType.memorySet { memoryPayloads.append(data) }
        }
        session.setMemory("")
        session.setMemory("", clearPaths: true)
        #expect(memoryPayloads.count == 2)
        if case .object(let o0) = memoryPayloads[0] { #expect(o0["clear_paths"] == nil) }
        if case .object(let o1) = memoryPayloads[1] { #expect(o1["clear_paths"] == .bool(true)) }
    }
}
