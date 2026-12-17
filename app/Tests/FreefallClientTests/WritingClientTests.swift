import Testing
@testable import FreefallClient
@testable import FreefallCore

@Suite struct WritingClientTests {
    @MainActor @Test func negotiatedOnlyAndSuppressedAfterStop() {
        var cfg = SessionConfig()
        cfg.captureEnabled = false
        #expect(!ClientSession(config: cfg).capabilities.contains("writing.draft"))
        cfg.writingDrafts = true
        let session = ClientSession(config: cfg)
        #expect(session.capabilities.contains("writing.draft"))
        var received = 0
        session.events.writing = { _ in received += 1 }
        let event = Envelope(type: EventType.writingResult, ts: 0, data: ["request_id": "xyz", "text": "example"])
        session.handle(Envelope(type: EventType.sessionCreated, ts: 0, data: ["session": "old"]))
        #expect(!session.requestWriting(.init(request_id: "a", instruction: "compose")))
        session.handle(event)
        #expect(received == 0)
        session.handle(Envelope(type: EventType.sessionCreated, ts: 0, data: ["session": "new", "writing_draft": true]))
        session.handle(event)
        #expect(session.supportsWriting && received == 1)
        session.userStop()
        session.handle(event)
        #expect(received == 1)
    }
}
