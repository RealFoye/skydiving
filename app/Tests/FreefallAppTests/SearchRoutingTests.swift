import Foundation
import SwiftUI
import Testing
import FreefallClient
import FreefallCore
@testable import FreefallApp

@Suite @MainActor struct SearchRoutingTests {
    /// The user's rule: a search request is done by the agent in the real
    /// browser (and Word or TextEdit). It never opens the public-search panel
    /// or a local document card in its place.
    @Test func typedAndSpokenSearchesGoStraightToTheAgent() throws {
        let requests = [
            "用浏览器搜索今天的天气",
            "用浏览器百度搜甲写到一个新的Word，再搜乙也写进去",
            "在这个学校官网搜某关键词",
            "用 Safari 在当前网站搜索甲和乙，写入新的 TXT",
        ]
        for request in requests {
            #expect(DocumentDraft.parse(request) == nil)
            for spoken in [false, true] {
                let state = onboardingState()
                state.mode = .background
                state.status = .connecting // queue the text; start no brain
                state.tasks = []
                var shown = 0
                state.presentSearch = { shown += 1 }
                if spoken { state.submitTranscript(request) } else { state.ask(request) }
                #expect(state.searchBoard == nil && shown == 0, "\(request)")
                #expect(state.laneBoard == nil && !state.hasDraft, "\(request)")
                #expect(state.pendingText.map(\.text) == [request], "\(request)")
            }
        }
    }

    /// The panel stays available from its own button.
    @Test func thePanelOpensOnlyFromItsButton() throws {
        let state = onboardingState()
        state.mode = .background
        state.tasks = []
        var shown = 0
        state.presentSearch = { shown += 1 }
        state.openSearch(SearchIntent(plan: .init(queries: ["甲"])))
        #expect(state.searchBoard != nil && shown == 1 && state.pendingText.isEmpty)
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
