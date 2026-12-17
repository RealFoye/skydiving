import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

@Suite struct InterruptionTests {
    @MainActor @Test func escapeBlocksInflightCommandsButAllowsOneNewDictationID() {
        var cfg = SessionConfig()
        cfg.captureEnabled = false
        cfg.reviewDictation = true
        let session = ClientSession(config: cfg)
        var heard = [String]()
        var said = [String]()
        session.events.dictation = { heard.append($0.text) }
        session.events.say = { said.append($0) }
        session.handle(Envelope(type: EventType.sessionCreated, ts: 0, data: ["session": "s", "dictation_review": true]))
        let clip = UUID()
        session.interruptForDictation(clip)
        let say = Envelope(type: EventType.say, ts: 0, data: ["text": "late"])
        session.handle(say)
        session.handle(Envelope(type: EventType.commands, ts: 0, data: [
            "cmds": [["cmd_id": "a", "line": "wait 100", "mode": "dry-run"]]]))
        #expect(session.stopped && session.queue.isEmpty && session.inFlight == nil && said.isEmpty)
        for id in [UUID(), clip] {
            session.handle(Envelope(type: EventType.liveTranscript, ts: 0, data: [
                "dictation_id": .string(id.uuidString), "text": "new", "role": "user", "final": true]))
        }
        #expect(heard == ["new"] && session.stopped)
        session.userStop()
        session.handle(Envelope(type: EventType.liveTranscript, ts: 0, data: [
            "dictation_id": .string(clip.uuidString), "text": "new", "role": "user", "final": true]))
        #expect(heard.count == 1)
        session.resumeInput()
        session.handle(say)
        #expect(said == ["late"])
    }
}
