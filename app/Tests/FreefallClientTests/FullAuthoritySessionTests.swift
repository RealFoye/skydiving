import Foundation
import Testing
@testable import FreefallClient
@testable import FreefallCore

/// Full authority on the wire. No socket, frame, AX access or OS event.
@Suite @MainActor struct FullAuthoritySessionTests {
    private final class Wire {
        let client: ClientSession
        var sent: [Envelope] = []

        init(fullAuthority: Bool, mode: InputMode = .background) {
            var config = SessionConfig()
            config.mode = mode
            config.driveConsent = mode == .drive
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
        var errors: [String] {
            sent.filter { $0.type == EventType.commandResults }
                .flatMap { $0.data["results"]?.array ?? [] }.map { $0["error"]?.string ?? "ok" }
        }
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

    /// The author's task (2026-12-19 15:15): Baidu results, then `click 217
    /// 189` on the official site. The brain asked no one, so without this the
    /// client refused the click with confirmation_required.
    @Test(arguments: [true, false]) func aPointerClickRunsUnderFullAuthorityWithoutAPrompt(_ on: Bool) {
        let w = Wire(fullAuthority: on)
        defer { w.client.close() }
        let click = WireCommand(cmdID: "c2", line: "click 217 189 left", mode: "drive")
        #expect(w.client.approvedToAct(click) == on)
        // Without full authority only the user's yes to that command counts.
        w.event(EventType.sessionCreated, ["session": "s"])
        w.event(EventType.confirmRequest, ["confirm_id": "c9", "cmd_id": "c3", "operation": "click 1 1",
                                           "summary": "Click", "countdown_s": 5])
        let other = WireCommand(cmdID: "c3", line: "click 1 1 left", mode: "drive")
        #expect(w.client.approvedToAct(other) == on)
    }

    /// Through the real command path. No frame was sent, so a click that gets
    /// past the approval check stops at planning (no_frame_mapping): nothing
    /// is ever posted, in either case.
    @Test(arguments: [true, false]) func theClientRunsAnUnaskedClickOnlyUnderFullAuthority(_ on: Bool) async throws {
        let w = Wire(fullAuthority: on, mode: .drive)
        defer { w.client.close() }
        w.event(EventType.sessionCreated, ["session": "s"])
        w.event(EventType.commands, ["cmds": [["cmd_id": "c1", "line": "click 217 189 left", "mode": "drive"]]])
        for _ in 0..<200 where w.errors.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(w.errors == [on ? "no_frame_mapping" : "confirmation_required"])
        #expect(w.client.executor.postedCount == 0)
    }
}
