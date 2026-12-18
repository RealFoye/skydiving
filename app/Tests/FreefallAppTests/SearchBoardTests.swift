import Foundation
import Testing
@testable import FreefallApp
@testable import FreefallCore

/// Exercise the production controller with a scripted, offline page source,
/// inert Esc listener and in-memory write receipt. No browser or disk I/O.
@Suite(.serialized) struct SearchBoardTests {
    @MainActor final class Peer {
        let state: AppState
        let board: SearchBoard
        var requests: [SearchRun.Request] = []
        var callbacks: [(SearchResponse?) -> Void] = []
        var writes: [(String, Bool)] = []
        var stopped = 0
        var watcherReleased = 0
        var escape: (() -> Void)?
        var failWrite = false

        init(output: SearchPlan.Output = .word, site: Bool = false) {
            state = onboardingState()
            state.mode = .background
            state.tasks = []
            let plan = SearchPlan(destination: site ? .site : .baidu, site: site ? "https://school.edu.cn/" : "",
                                  queries: ["火星", "金星"], output: output)
            board = SearchBoard(SearchIntent(plan: plan), resumeSession: false)
            state.searchBoard = board
            board.watch = { [weak self] action in
                self?.escape = action
                return { [weak self] in self?.watcherReleased += 1 }
            }
            board.fetch = { [weak self] request, allowed, check, done in
                #expect(allowed() && check())
                self?.requests.append(request)
                self?.callbacks.append(done)
                return { [weak self] in self?.stopped += 1 }
            }
            board.saveNew = { [weak self] body, plain, id, claim in
                try claim()
                self?.writes.append((body, plain))
                if self?.failWrite == true { throw NativeDocument.Problem.uncertain }
                return URL(fileURLWithPath: "/offline/\(id.uuidString)." + (plain ? "txt" : "docx"))
            }
        }

        func respond(_ index: Int, html: String? = nil) throws {
            try #require(callbacks.indices.contains(index))
            let request = requests[index]
            let term = request.term ?? ""
            let content = html ?? "<title>\(term)</title><article><h3><a href='/news'>\(term)</a></h3><p>一段公开的静态摘要</p></article>"
            callbacks[index](SearchResponse(url: request.url, status: 200, mime: "text/html", charset: "UTF-8", data: Data(content.utf8)))
        }
        func wait(_ ready: () -> Bool) async throws {
            for _ in 0..<300 {
                if ready() { return }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try #require(ready())
        }

        func complete() async throws {
            board.start(state: state)
            try respond(0)
            try await wait { self.requests.count == 2 }
            try respond(1)
            try await wait { self.board.run?.phase == .review }
        }
    }

    @MainActor @Test func oneApprovalTwoOrderedQueriesSingleEditedFile() async throws {
        for kind in [SearchPlan.Output.word, .text] {
            let p = Peer(output: kind)
            #expect(p.requests.isEmpty && p.writes.isEmpty)
            try await p.complete()
            #expect(p.requests.map(\.term) == ["火星", "金星"])
            #expect(p.board.draft.contains("1. 火星") && p.board.draft.contains("2. 金星"))
            #expect(p.writes.isEmpty)
            p.board.draft += "\n用户改动"
            p.board.save(state: p.state)
            p.board.save(state: p.state)
            p.board.start(state: p.state)
            #expect(p.writes.count == 1)
            #expect(p.writes.first?.0.hasSuffix("用户改动") == true)
            #expect(p.writes.first?.1 == (kind == .text))
            #expect(p.board.run?.phase == .saved && p.board.saved != nil)
            #expect(p.watcherReleased == 1 && p.requests.count == 2)
            #expect(p.state.tasks.isEmpty && p.state.session == nil)
        }
    }

    @MainActor @Test func siteWithoutUsableSearchDoesNotSubmitAnythingElse() async throws {
        let p = Peer(site: true)
        p.board.start(state: p.state)
        try p.respond(0, html: "<form action='https://www.baidu.com/s'><input type=search name=q></form>")
        try await p.wait { p.board.run?.phase == .failed(.form) }
        p.board.save(state: p.state)
        p.board.start(state: p.state)
        #expect(p.requests.count == 1 && p.requests.first?.term == nil && p.writes.isEmpty)
        #expect(p.board.draft.isEmpty && p.board.issue != nil)
    }

    @MainActor @Test func doubleEscapeAndConsentDriftDiscardLateReplies() throws {
        for changed in [false, true] {
            let p = Peer()
            p.board.start(state: p.state)
            if changed { p.board.plan.queries[0] = "different" } else { p.escape?() }
            try p.respond(0)
            #expect(p.board.run?.phase == .cancelled)
            #expect(p.watcherReleased == 1 && p.requests.count == 1 && p.writes.isEmpty)
            #expect(p.stopped == (changed ? 0 : 1))
        }
    }

    @MainActor @Test func unknownWriteOutcomeNeverOffersASecondWrite() async throws {
        let p = Peer()
        try await p.complete()
        p.failWrite = true
        p.board.save(state: p.state)
        p.board.save(state: p.state)
        #expect(p.board.run?.phase == .failed(.document))
        #expect(p.writes.count == 1 && p.board.saved == nil && p.board.issue != nil)
    }

    @MainActor @Test func rehearsalAndMissingStopControlBlockEvenTheSiteProbe() {
        let p = Peer(site: true)
        p.state.mode = .dryRun
        p.board.start(state: p.state)
        #expect(p.requests.isEmpty && p.board.editing)
        p.state.mode = .background
        p.board.watch = { _ in nil }
        p.board.start(state: p.state)
        #expect(p.requests.isEmpty && p.board.editing && p.board.issue != nil)
    }
}
