import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Full authority on the wire. No socket, frame, AX access or OS event.
@Suite @MainActor struct FullAuthoritySessionTests {
    private final class Wire {
        let client: ClientSession
        var sent: [Envelope] = []

        init(fullAuthority: Bool) {
            var config = SessionConfig()
            config.mode = .background
            config.captureEnabled = false
            config.inputTap = false
            config.fullAuthority = fullAuthority
            config.confirmations = !fullAuthority
            client = ClientSession(config: config)
            client.connection.sentTap = { [weak self] in self?.sent.append($0) }
            client.confirmContextProvider = { ConfirmContext(frontmostApp: "Fixture") }
        }

        func event(_ name: String, _ data: JSONValue) {
            client.handle(Envelope(type: name, session: "s", ts: 1, data: data))
        }

        var create: Envelope? { sent.first { $0.type == EventType.sessionCreate } }
        var replies: [Bool] { sent.filter { $0.type == EventType.confirmReply }.compactMap { $0.data["approved"]?.bool } }
    }

    @Test(arguments: [true, false]) func sessionCreateCarriesTheOptInOnlyWhenOn(_ on: Bool) throws {
        let w = Wire(fullAuthority: on)
        defer { w.client.close() }
        w.client.opened()
        let create = try #require(w.create)
        #expect(create.data["full_authority"]?.bool == (on ? true : nil))
        #expect(create.data["confirmations"]?.bool == (on ? false : nil))
    }

    @Test(arguments: [true, false]) func aPromptFromTheBrainIsAnsweredOnlyUnderFullAuthority(_ on: Bool) {
        let w = Wire(fullAuthority: on)
        defer { w.client.close() }
        w.event(EventType.sessionCreated, ["session": "s"])
        w.event(EventType.confirmRequest, ["confirm_id": "c1", "cmd_id": "x", "operation": "press #1",
                                           "summary": "Send", "countdown_s": 5])
        // Without an overlay and outside dry-run the headless answer is no.
        #expect(w.replies == [on])
    }
}
