import AVFoundation
import Foundation
import Testing
@testable import FreefallApp
@testable import FreefallClient
@testable import FreefallCore

@Suite @MainActor struct SteeringAppTests {
    private func running() -> AppState {
        let s = onboardingState()
        s.mode = .background
        s.captureMode = .app
        s.privateApp = "Fixture"
        s.status = .connected
        s.brainSession = "sample"
        s.tasks = [TaskRecord(id: "a", run: "sample/1", title: "Draft", state: "active",
                              started: Date(), ended: nil, mode: "background")]
        return s
    }

    @Test func unsupportedCorrectionNeedsAFullRewriteEvenAfterStop() {
        let s = running()
        s.status = .connecting
        s.ask("取消封面")
        s.tasks[0].state = "stopped"
        #expect(s.needsCorrectionRewrite)
        s.submitCorrection()
        #expect(s.pendingCorrection == "" && s.pendingText.isEmpty)
        s.pendingCorrection = "改成下周四"
        s.submitCorrection()
        #expect(s.pendingText.isEmpty && s.pendingCorrection != nil)
        s.pendingCorrection = "在日历中查看下周四的日程"
        s.submitCorrection()
        #expect(s.pendingText.map(\.text) == ["在日历中查看下周四的日程"])
    }

    @Test func holdToTalkStopsBeforeMicrophoneDecisionAndDenialDoesNotResume() {
        let s = running()
        var cfg = SessionConfig()
        cfg.captureEnabled = false
        cfg.inputTap = false
        let client = ClientSession(config: cfg)
        s.session = client
        defer { client.close() }
        var packets: [String] = []
        client.onSendEvent = { kind, _ in packets.append(kind) }
        var stoppedBeforePermission = false
        s.micPermission = {
            stoppedBeforePermission = client.stopped && packets == [EventType.inputNack]
            return .denied
        }
        s.startListening()
        #expect(stoppedBeforePermission && client.stopped)
        #expect(!s.listening && !s.dictationIsCorrection && s.pendingText.isEmpty && packets.count == 1)
    }

    @Test func speechReviewCannotBeDisabledForAnInterruption() async throws {
        let s = running()
        s.reviewSpeech = false
        s.macMandarin = true
        s.micPermission = { .authorized }
        s.startMicrophone = {}
        s.stopMicrophone = {}
        s.recognizeMandarin = { _ in "改成下周四" }
        s.startListening()
        let id = try #require(s.dictationID)
        s.receivePreview(id: id, stable: "改成", tentative: "周五")
        #expect(s.pendingCorrection == nil && s.pendingText.isEmpty)
        s.mic.onChunk?(Data([0, 1]))
        s.stopListening()
        await s.recognition?.value
        #expect(s.transcriptIsFinal && s.speechCaption?.requiresReview == true)
        s.confirmCaption(id: id, explicit: false)
        #expect(s.pendingCorrection == nil && s.pendingText.isEmpty)
        s.confirmCaption(id: id)
        #expect(s.pendingCorrection == "改成下周四" && s.pendingText.isEmpty)
        s.discardCorrection()
        #expect(s.pendingCorrection == nil && s.heldCorrection == nil)
    }

    @Test func typedReviewGoesStraightToTheBoundSocketAndNeverThroughDocumentRouting() throws {
        let s = running()
        var cfg = SessionConfig()
        cfg.mode = .background
        cfg.captureMode = .app
        cfg.targetApp = "Fixture"
        cfg.inputTap = false
        cfg.captureOnDemand = true
        let client = ClientSession(config: cfg)
        defer { client.close() }
        s.session = client
        s.observeSteering(client)
        var sent: [Envelope] = []
        var now = 1.0
        client.captureStarter = {}
        client.captureStopper = {}
        client.onSendMedia = { _ in }
        client.connection.sentTap = { sent.append($0) }
        client.steering.simulatedClock = { now }
        client.steering.simulatedWindow = {
            let process = ProcessIdentity(pid: 9, startSec: 10, startUsec: 11)
            let identity = LaneWindowID(process: process, number: 123, app: "Fixture", title: "Draft")
            return SteeringWindow(identity: identity, matches: { true }, read: { _ in
                let field = AXElementInfo(role: "AXTextArea", x: 1, y: 1, w: 20, h: 20, n: 1)
                return SteeringReading(entries: [], elements: [field], focused: 1, truncated: false)
            }, write: { _, _, _ in fatalError() })
        }
        func event(_ type: String, _ payload: JSONValue) {
            client.handle(Envelope(type: type, session: "sample", ts: now, data: payload))
        }
        func frame(_ number: UInt32) {
            let display = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 360, heightPt: 240, scale: 1)
            client.sendFrame(CapturedFrame(jpeg: Data([1, 2, 3]), seq: number, ts: now,
                                           width: 360, height: 240, display: display, cropped: true, windows: 1))
        }
        event(EventType.sessionCreated, ["session": "sample", "task_steering": true])
        client.sendText("修改标题")
        frame(4)
        event(EventType.taskUpdated, ["task_id": 1, "state": "active", "origin": "user"])
        s.ask("取消封面")
        #expect(s.steeringReview?.phase == .awaitingStop && !s.canSubmitCorrection)
        let nonce = try #require(sent.last?.data["revision_id"]?.string)
        now += 1
        event(EventType.taskUpdated, ["task_id": 1, "state": "stopped", "revision_id": .string(nonce)])
        s.tasks[0].state = "stopped"
        #expect(s.canSubmitCorrection)
        s.pendingCorrection = "新建 Word 文档，输入标题"
        #expect(!s.canSubmitCorrection)
        s.submitCorrection()
        #expect(!s.hasDraft && s.pendingText.isEmpty)
        s.pendingCorrection = "改成下周四"
        s.submitCorrection()
        s.submitCorrection()
        #expect(!s.canSubmitCorrection && s.steeringReview?.phase == .awaitingFrame)
        now += 1
        frame(5)
        let appends = sent.filter { $0.type == EventType.inputTextAppend }
        #expect(appends.count == 2 && appends.last?.data == ["text": "改成下周四", "revision_id": .string(nonce)])
        #expect(s.pendingText.isEmpty && !s.hasDraft)
        event(EventType.taskUpdated, ["task_id": 2, "state": "active", "origin": "user", "revision_id": .string(nonce)])
        #expect(s.pendingCorrection == nil && s.steeringReview == nil && !client.stopped)
    }
}
