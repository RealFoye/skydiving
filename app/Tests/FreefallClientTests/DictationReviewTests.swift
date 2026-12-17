import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

@Suite struct DictationReviewTests {
    @MainActor @Test func reviewNegotiationAndLiveAreSeparate() throws {
        var cfg = SessionConfig()
        cfg.captureEnabled = false
        #expect(!ClientSession(config: cfg).capabilities.contains("dictation.review"))
        cfg.reviewDictation = true
        let session = ClientSession(config: cfg)
        #expect(session.capabilities.contains("dictation.review"))
        var received = 0, live = 0
        session.events.dictation = { _ in received += 1 }
        session.events.liveTranscript = { _ in live += 1 }
        let clip = Envelope(type: EventType.liveTranscript, ts: 0, data: [
            "dictation_id": "clip-1", "text": "hello", "role": "user", "final": true])
        session.handle(Envelope(type: EventType.sessionCreated, ts: 0, data: ["session": "old"]))
        session.handle(clip)
        #expect(!session.reviewsDictation && received == 0 && live == 0)
        session.handle(Envelope(type: EventType.sessionCreated, ts: 0, data: ["session": "new", "dictation_review": true]))
        session.handle(clip)
        session.handle(Envelope(type: EventType.liveTranscript, ts: 0, data: ["text": "hello", "role": "user", "final": true]))
        #expect(session.reviewsDictation && received == 1 && live == 1)
        session.userStop()
        session.handle(clip)
        #expect(received == 1)
        let point = ClientState.Point(x: 1, y: 2)
        let data = try JSONValue.from(InputTextAppend(text: "click", pointer: point))
        #expect(data["pointer"] == ["x": 1, "y": 2])
        #expect(try JSONValue.from(InputTextAppend(text: "click")) == ["text": "click"])
    }
}
