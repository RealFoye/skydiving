import Foundation
import SwiftUI
import Testing
import FreefallClient
import FreefallCore
@testable import FreefallApp

@Suite @MainActor struct SearchRoutingTests {
    @Test func typedAndSpokenCompoundSearchStayBeforeWritingAndModelRoutes() throws {
        let request = "用浏览器百度搜甲写到一个新的Word，再搜乙也写进去"
        #expect(DocumentDraft.parse(request) == nil)
        for spoken in [false, true] {
            let state = onboardingState()
            state.mode = .background
            state.tasks = []
            state.documentDraft = DocumentDraft(kind: .newText, body: "keep this old draft")
            var shown = 0
            state.presentSearch = { shown += 1 }
            state.ensureBrain = { _, _ in Issue.record("Should not launch a brain") }
            if spoken { state.submitTranscript(request) } else { state.ask(request) }
            let board = try #require(state.searchBoard)
            #expect(shown == 1 && board.plan.queries == ["甲", "乙"] && board.plan.output == .word)
            #expect(board.editing && board.run == nil && state.documentDraft?.body == "keep this old draft")
            #expect(state.session == nil && state.pendingText.isEmpty && state.tasks.isEmpty && state.laneBoard == nil)
            #expect(FloatingBar(state: state).status.contains(board.notice))
            #expect(!state.canOpenLanes && state.localDenial(for: NativeDocument.wordApp) != nil)
            state.startMicrophone = { Issue.record("Must not open the microphone") }
            state.startListening()
            state.setLive(true)
            state.connect()
            state.openLanes()
            #expect(!state.listening && !state.live && state.session == nil && state.laneBoard == nil)
        }
    }

    @Test func unverifiedOfficialWebsiteNeverFallsThroughToAnAssistant() throws {
        let state = onboardingState()
        state.mode = .background
        state.tasks = []
        state.ensureBrain = { _, _ in Issue.record("Should remain local") }
        state.ask("在这个学校官网搜某关键词")
        let board = try #require(state.searchBoard)
        #expect(board.plan.destination == .site && board.plan.site.isEmpty)
        #expect(!board.ready && board.browsers.isEmpty)
        board.fetch = { _, _, _, _ in Issue.record("No network request"); return {} }
        board.start(state: state)
        #expect(board.run == nil && state.pendingText.isEmpty)
        #expect(state.documentDraft == nil && state.chatDraft == nil)
    }

    @Test func anonymousReviewPanelRendersInBothLanguages() throws {
        let state = onboardingState()
        state.mode = .background
        let intent = try #require(SearchIntent.parse("用 Safari 在当前网站搜索甲和乙，写入新的 Word"))
        let board = SearchBoard(intent, resumeSession: false)
        state.searchBoard = board
        #expect(!board.ready)
        for language in [UILanguageChoice.chinese, .english] {
            Lang.$override.withValue(language) {
                let view = SearchPanelView(state: state, board: board).frame(width: 640, height: 610)
                let renderer = ImageRenderer(content: view)
                #expect(renderer.cgImage != nil)
            }
        }
    }
}
