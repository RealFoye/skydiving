import Foundation
import FreefallClient
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

@Suite @MainActor struct LaneBoardTests {
    @Test func typingAndSpeechOnlyPrefillTheSameLocalAssignments() throws {
        let request = "一边在 Safari 查天气，一边在备忘录起草提醒，同时在地图查路线"
        for spoken in [false, true] {
            let state = onboardingState()
            state.mode = .background
            state.tasks = []
            var shown = 0
            state.presentLanes = { shown += 1 }  // never create a panel or enumerate windows
            state.ensureBrain = { _, _ in Issue.record("Opening assignments must not start the brain") }
            if spoken { state.submitTranscript(request) } else { state.ask(request) }
            let board = try #require(state.laneBoard)
            #expect(board.goals == ["在 Safari 查天气", "在备忘录起草提醒", "在地图查路线"])
            #expect(shown == 1 && board.phase == .editing && !board.valid)
            #expect(state.status == .off && state.pendingText.isEmpty && state.tasks.isEmpty)
            #expect(!state.hasDraft && state.session == nil && !state.localBusy)
            #expect(FloatingBar(state: state).status.contains(board.notice))
            #expect(!FloatingBar(state: state).status.contains("Safari"))
            board.review(state: state)
            board.start(state: state)
            #expect(board.phase == .editing && !board.busy)
        }
    }

    @Test func allocationExcludesLiveForegroundAndRegularTaskRoutes() {
        let state = onboardingState()
        state.mode = .background
        state.tasks = []
        state.openLanes()
        #expect(state.laneBoard != nil)
        state.ensureBrain = { _, _ in Issue.record("An ordinary reconnect must be blocked") }
        state.startMicrophone = { Issue.record("Microphone must stay closed") }
        state.connect()
        state.setLive(true)
        state.startListening()
        state.ask("新建 Word 文档，输入一段话")
        state.ask("Replay", replay: true)
        #expect(state.localDenial(for: "com.microsoft.Word") != nil)
        #expect(!state.canChangeConfirmation && !state.live && !state.listening)
        #expect(state.pendingText.isEmpty && !state.hasDraft && state.session == nil)
    }

    @Test func cannotEscalateRehearsalOrInterruptAnActiveTask() {
        let state = onboardingState()
        state.mode = .dryRun
        state.openLanes()
        #expect(state.laneBoard == nil)
        state.mode = .background
        state.awaitingTaskStart = true
        state.openLanes()
        #expect(state.laneBoard == nil)
        state.awaitingTaskStart = false
        state.writeLocked = true
        state.openLanes()
        #expect(state.laneBoard == nil)
        state.writeLocked = false
        state.provider = "Demo"
        state.openLanes()
        #expect(state.laneBoard == nil)
    }

    @Test func localPanelRendersInBothLanguagesAndHandlesThirdTask() {
        let state = onboardingState()
        let board = LaneBoard(goals: [])
        #expect(board.drafts.count == 2)
        board.addOrRemoveThird()
        #expect(board.drafts.count == 3)
        for language in [UILanguageChoice.chinese, .english] {
            Lang.$override.withValue(language) {
                let panel = LanePanelView(state: state, board: board).frame(width: 624, height: 544)
                let renderer = ImageRenderer(content: panel)
                #expect(renderer.cgImage != nil)
            }
        }
        board.addOrRemoveThird()
        #expect(board.drafts.count == 2)
        state.showLaneCursors = false
        #expect(!state.overlay.model.showLaneCursors)
    }
}
