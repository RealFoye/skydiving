import Foundation
import Testing
@testable import FreefallCore

@Suite struct SearchRunTests {
    func run(_ plan: SearchPlan) throws -> SearchRun {
        try #require(SearchRun(authorising: plan, intent: SearchIntent(plan: plan), chosePublic: false))
    }
    func reply(_ request: SearchRun.Request, content: String? = nil) -> SearchResponse {
        let q = request.term ?? "none"
        let html = content ?? """
        <title>\(q) — search</title>
        <div class="result c-container"><h3><a href="/info">\(q) · item</a></h3>
        <div class="c-abstract">Evidence on the public page about \(q).</div></div>
        """
        return SearchResponse(url: request.url, status: 200, mime: "text/html", charset: "UTF-8", data: Data(html.utf8))
    }

    @Test func directOfficialJumpAndOneNewDocumentAfterAllEvidence() throws {
        let plan = SearchPlan(destination: .baidu, queries: ["甲", "乙"], output: .word)
        var state = try run(plan)
        let next = state.next(current: plan)
        let first = try #require(next)
        #expect(first.url.absoluteString == "https://www.baidu.com/s?wd=%E7%94%B2")
        let duplicate = state.next(current: plan)
        #expect(duplicate == nil)
        state.finish(first, response: reply(first), current: plan)
        #expect(state.phase == .ready && state.initialDraft == nil)
        let premature = state.claim(body: "Not yet", current: plan)
        #expect(premature == nil)
        let another = state.next(current: plan)
        let second = try #require(another)
        #expect(second.url.absoluteString == "https://www.baidu.com/s?wd=%E4%B9%99")
        state.finish(first, response: reply(first), current: plan)
        #expect(state.phase == .loading(second))
        state.finish(second, response: reply(second), current: plan)
        #expect(state.phase == .review && state.hits.map(\.query) == ["甲", "乙"])
        let full = try #require(state.initialDraft)
        #expect(full.hasPrefix("1. 甲") && full.contains("2. 乙"))
        #expect(full.contains(first.url.absoluteString) && full.contains(second.url.absoluteString))
        let write = state.claim(body: full + "\nEdited", current: plan)
        let doc = try #require(write)
        #expect(doc.body.hasSuffix("Edited") && doc.output == .word)
        let twice = state.claim(body: full, current: plan)
        #expect(twice == nil)
        state.finishDocument(id: UUID(), verified: true)
        #expect(state.phase == .writing(doc.id))
        state.finishDocument(id: doc.id, verified: true)
        #expect(state.phase == .saved)
    }

    @Test func oneSiteProbeThenOnlySameOriginQueries() throws {
        let plan = SearchPlan(destination: .site, site: "https://abc.edu.cn/", queries: ["Mars", "Venus"], output: .text)
        var state = try run(plan)
        let pending = state.next(current: plan)
        let page = try #require(pending)
        #expect(page.term == nil && page.url.absoluteString == plan.site)
        let form = #"<form action="/site/search.html"><input name="keyword" type="search"></form>"#
        state.finish(page, response: reply(page, content: form), current: plan)
        for term in plan.queries {
            let next = state.next(current: plan)
            let request = try #require(next)
            #expect(request.url.absoluteString == "https://abc.edu.cn/site/search.html?keyword=" + term)
            state.finish(request, response: reply(request), current: plan)
        }
        let body = try #require(state.initialDraft)
        let pendingDoc = state.claim(body: body, current: plan)
        let doc = try #require(pendingDoc)
        #expect(doc.output == .text)
        state.finishDocument(id: doc.id, verified: false)
        #expect(state.phase == .failed(.document))
        let retry = state.claim(body: body, current: plan)
        #expect(retry == nil)
    }

    @Test func missingOrForeignSiteFormNeverSendsTerm() throws {
        for html in ["<html>Search box missing</html>", "<form action='https://www.baidu.com/s'><input name=q type=search></form>"] {
            let plan = SearchPlan(destination: .site, site: "https://school.edu/", queries: ["private"])
            var state = try run(plan)
            let pending = state.next(current: plan)
            let request = try #require(pending)
            #expect(!request.url.absoluteString.contains("private"))
            state.finish(request, response: reply(request, content: html), current: plan)
            #expect(state.phase == .failed(.form))
            let next = state.next(current: plan)
            #expect(next == nil)
        }
    }

    @Test func staleOrWrongResultCannotAdvanceOrWritePartialDraft() throws {
        for successBeforeFailure in [true, false] {
            let plan = SearchPlan(destination: .google, queries: ["Mars", "Moon"], output: .text)
            var state = try run(plan)
            if successBeforeFailure {
                let next = state.next(current: plan)
                let first = try #require(next)
                state.finish(first, response: reply(first), current: plan)
            }
            let pending = state.next(current: plan)
            let request = try #require(pending)
            state.finish(request, response: reply(request, content: "<title>Mars</title>No verifiable hit"), current: plan)
            #expect(state.phase == .failed(.result) && state.initialDraft == nil)
            let next = state.next(current: plan)
            let partial = state.claim(body: "partial", current: plan)
            #expect(next == nil && partial == nil)
        }
    }

    @Test func cancelledOrChangedRequestsAreTerminal() throws {
        let plan = SearchPlan(destination: .bing, queries: ["Café"], output: .word)
        var changed = plan
        changed.queries = ["Cafe\u{301}"]
        #expect(!plan.identical(to: changed))
        var state = try run(plan)
        let pending = state.next(current: plan)
        let first = try #require(pending)
        state.cancel()
        state.finish(first, response: reply(first), current: plan)
        #expect(state.phase == .cancelled && state.hits.isEmpty)
        var other = try run(plan)
        let request = other.next(current: changed)
        #expect(request == nil && other.phase == .failed(.changed))
    }

    @Test func networkMetadataMustMatchTheExactApprovedRequest() throws {
        let plan = SearchPlan(destination: .bing, queries: ["Mars"])
        var state = try run(plan)
        let pending = state.next(current: plan)
        let request = try #require(pending)
        let ok = reply(request)
        #expect(ok.acceptable(for: request.url))
        for url in ["http://www.bing.com/search?q=Mars", "https://www.bing.com/search?q=Moon",
                    "https://www.bing.com/search?q=Mars&key=unknown", "https://www.bing.com.other.org/search?q=Mars"] {
            let foreign = try #require(URL(string: url))
            #expect(!ok.acceptable(for: foreign))
        }
        for bad in [SearchResponse(url: request.url, status: 302, mime: "text/html", charset: nil, data: ok.data),
                    SearchResponse(url: request.url, status: 200, mime: "text/html", charset: "GBK", data: ok.data),
                    SearchResponse(url: request.url, status: 200, mime: "text/xml", charset: nil, data: ok.data),
                    SearchResponse(url: request.url, status: 200, mime: "text/html", charset: nil, data: ok.data, redirectedOrDownload: true)] {
            #expect(!bad.acceptable(for: request.url))
        }
        state.finish(request, response: ok, current: plan)
        #expect(state.phase == .review && state.initialDraft == nil)
        let noWrite = state.claim(body: "extra", current: plan)
        #expect(noWrite == nil)
    }
}
