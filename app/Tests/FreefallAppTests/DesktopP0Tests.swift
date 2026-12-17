import Foundation
import Testing
import FreefallCore
@testable import FreefallApp

@Suite struct DesktopP0Tests {
    struct Examples: Decodable {
        struct Results: Decodable {
            let rows: [String]
            let kind, name: String
            let index: Int?
        }
        struct Write: Decodable {
            let before, current, original: String
            let readback: [String]
            let writes: Int
            let verified: Bool
        }
        let chats: [[String]]
        let results: [Results]
        let writes: [Write]
    }
    func examples() throws -> Examples {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { url.deleteLastPathComponent() }
        return try JSONDecoder().decode(Examples.self, from: Data(contentsOf: url.appendingPathComponent("tests/fixtures/desktop_p0.json")))
    }

    @MainActor @Test func sameDraftForTypingAndDictation() throws {
        let s = onboardingState()
        s.mode = .background
        s.status = .connecting
        for row in try examples().chats {
            let expected = ChatDraft(kind: row[1] == "group" ? .group : .person, recipient: row[2], body: row[3])
            s.ask(row[0])
            #expect(s.chatDraft == expected, "\(row[0])")
            s.discardDraft()
            s.submitTranscript(row[0])
            #expect(s.chatDraft == expected, "\(row[0])")
            #expect(s.pendingText.isEmpty)
            s.discardDraft()
        }
    }

    @Test func categoryIsMandatory() throws {
        for item in try examples().results {
            let chat = ChatDraft(kind: item.kind == "group" ? .group : .person, recipient: item.name, body: "你好")
            let rows = item.rows.map { WeChatSearch.Row(name: $0, selectable: true) }
            #expect(WeChatSearch.candidate(rows, for: chat) == item.index)
        }
    }

    @MainActor @Test func similarNamesRequireAnExplicitChoiceWithoutChangingTheBody() {
        let s = onboardingState()
        s.mode = .background
        s.status = .connecting
        s.speechVocabulary = "联系人：小林，群聊：小临，联系人：小琳，群聊：周末骑行群"
        let phrase = "微信给小林发消息说明天见"
        s.submitTranscript(phrase)
        #expect(s.reviewInput == phrase)
        #expect(s.chatDraft?.recipient == "小林")
        #expect(s.nameSuggestions == ["小琳"] && s.requiresNameChoice)
        let bar = FloatingBar(state: s)
        #expect(bar.hasDetails && !bar.status.contains("小林") && !bar.title.contains("明天见"))
        s.chooseRecipient("小临")
        #expect(s.requiresNameChoice && s.chatDraft?.recipient == "小林")
        s.chooseRecipient("小琳")
        #expect(!s.requiresNameChoice && s.chatDraft?.recipient == "小琳")
        #expect(s.chatDraft?.body == "明天见")
        s.chatDraft?.kind = .group
        #expect(s.nameSuggestions == ["小临"] && !s.nameChosen)
        s.submitTranscript("给周某奇行群发消息说明天见。")
        #expect(s.nameSuggestions == ["周末骑行群"] && s.requiresNameChoice)
        #expect(s.chatDraft?.recipient == "周某奇行群")
        s.chooseRecipient("周末骑行群")
        #expect(s.chatDraft == ChatDraft(kind: .group, recipient: "周末骑行群", body: "明天见"))
        s.ask("给周末骑型群发消息说明天见")
        #expect(s.reviewInput == nil)
        #expect(s.nameSuggestions == ["周末骑行群"])
        s.chooseRecipient("周末骑型群")
        #expect(!s.requiresNameChoice && s.chatDraft?.recipient == "周末骑型群")
        #expect(!s.localBusy && s.pendingText.isEmpty)
    }

    @MainActor @Test func userEditsScopeChangesAndLateClaimsInvalidateApprovals() {
        let s = onboardingState()
        s.mode = .background
        s.status = .connecting
        s.ask("微信给小林发消息说明天见")
        let app = WeChatSearch.app
        let old = s.reviewVersion
        let ticket = s.beginLocal("test")
        s.chatDraft?.body = "后天见"
        #expect(!s.claimWrite(ticket: ticket, review: old, app: app))
        let review = s.reviewVersion
        s.chatDraft?.recipient = "小琳"
        #expect(!s.claimWrite(ticket: ticket, review: review, app: app))
        s.captureMode = .app
        s.privateApp = "备忘录"
        #expect(!s.claimWrite(ticket: ticket, review: s.reviewVersion, app: app))
        s.cancelLocalAction()
        #expect(!s.claimWrite(ticket: ticket, review: s.reviewVersion, app: app))
        #expect(!s.writeLocked)
    }

    @MainActor @Test func uncertainResultCannotBeRetriedOrResetByReplay() {
        let s = onboardingState()
        s.mode = .background
        s.status = .connecting
        s.ask("新建一个 Word 文档，输入明天上午九点开会")
        let review = s.reviewVersion
        #expect(s.documentDraft == DocumentDraft(kind: .newWord, body: "明天上午九点开会"))
        let ticket = s.beginLocal("test")
        #expect(s.claimWrite(ticket: ticket, review: review, app: NativeDocument.wordApp))
        #expect(!s.claimWrite(ticket: ticket, review: review, app: NativeDocument.wordApp))
        s.endLocal("timeout", ok: false)
        s.ask("新建 Word 文档")
        s.ask("打开微信", replay: true)
        #expect(s.reviewVersion == review && s.writeLocked && s.pendingText.isEmpty)
        #expect(s.localElapsedMS != nil && FloatingBar(state: s).hasDetails)
        s.discardDraft()
        #expect(!s.writeLocked && !s.hasDraft)
    }

    @MainActor @Test func wordBodyCannotChangeTheChosenAction() {
        let s = onboardingState()
        s.mode = .background
        s.status = .connecting
        #expect(DocumentDraft.parse("新建一个 ward文档输入明天上午 9:00开会。") ==
                DocumentDraft(kind: .newWord, body: "明天上午 9:00开会"))
        #expect(DocumentDraft.parse("新建一个 ward") == nil)
        #expect(DocumentDraft.parse("新建一个 password") == nil)
        for text in ["不要忘了带伞", "发送通知", "微信给小林发消息", "在备忘录里画小猪", "新建一个文件"] {
            s.submitTranscript("在 Word 文档里输入" + text)
            #expect(s.documentDraft == DocumentDraft(kind: .existingBlankWord, body: text))
            #expect(s.chatDraft == nil && s.pendingText.isEmpty)
        }
        s.wordTarget = WordTarget(windowID: 7, name: "文档", fullName: "/A/文档", pid: 40, review: s.reviewVersion)
        s.documentDraft?.body = "新正文"
        #expect(s.wordTarget == nil)
    }

    @Test func onlyRepeatReadbackNeverTheWrite() async throws {
        for example in try examples().writes {
            var writes = 0, verified = false
            var values = example.readback[...]
            do {
                try await VerifiedWrite.fill("明天见", read: {
                    guard example.before == example.current else { return nil }
                    if writes == 0 { return example.original }
                    return values.popFirst() ?? ""
                }, claim: { true }, submit: { writes += 1; return true }, wait: {})
                verified = true
            } catch is VerifiedWrite.Issue {}
            #expect(verified == example.verified && writes == example.writes)
        }
    }

    @Test func recheckAfterClaimAndStopOnChangedReadback() async throws {
        for replacement in [nil, "草稿", ""] as [String?] {
            var writes = 0, claimed = false
            do {
                try await VerifiedWrite.fill("明天见", read: {
                    if !claimed { return "" }
                    if writes == 0 { return replacement }
                    return nil
                }, claim: { claimed = true; return true }, submit: { writes += 1; return true }, wait: {})
                Issue.record("A changed target must not report success")
            } catch let problem as VerifiedWrite.Issue {
                #expect(problem == (replacement == "" ? .uncertain : .changed))
            }
            #expect(writes == (replacement == "" ? 1 : 0))
        }
    }

    @Test func exactTextAndNoOverwriteOnDisk() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).docx")
        defer { try? FileManager.default.removeItem(at: url) }
        let body = "明天上午九点开会\n第二行 🐷"
        try NativeDocument.writeDocx(body, to: url)
        let original = try Data(contentsOf: url)
        #expect(throws: (any Error).self) { try NativeDocument.writeDocx("另一份", to: url) }
        #expect(try Data(contentsOf: url) == original)
        #expect(NativeDocument.wordMatches("明天上午九点开会\r第二行 🐷\r", body: body))
        #expect(!NativeDocument.wordMatches("明天上午九点开会", body: body))
        #expect(!NativeDocument.wordMatches(body + "额外", body: body))
    }

    @Test func twoSimilarWordDocumentsCannotShareOneApproval() throws {
        let review = UUID()
        let original = WordTarget(windowID: 1, name: "文档", fullName: "/A/文档", pid: 10, review: review)
        var claims = 0, writes = 0
        func submit(_ current: WordTarget) throws {
            try NativeDocument.writeReviewedWord(original, body: "明天见", review: review,
                inspect: { _ in current }, claim: { claims += 1 }, write: { target, body in
                    #expect(target == original && body == "明天见")
                    writes += 1
                })
        }
        for other in [WordTarget(windowID: 2, name: "文档", fullName: "/A/文档", pid: 10, review: review),
                      WordTarget(windowID: 1, name: "文档", fullName: "/B/文档", pid: 10, review: review),
                      WordTarget(windowID: 1, name: "文档", fullName: "/A/文档", pid: 11, review: review)] {
            #expect(throws: NativeDocument.Problem.changed) { try submit(other) }
        }
        #expect(writes == 0 && claims == 0)
        try submit(original)
        #expect(writes == 1 && claims == 1)
    }

    @Test func ambiguousOrUnavailableExactMatchesNeverSelectARow() {
        let draft = ChatDraft(kind: .person, recipient: "小林", body: "你好")
        let rows = [WeChatSearch.Row(name: "联系人", selectable: false),
                    WeChatSearch.Row(name: "小林", selectable: true),
                    WeChatSearch.Row(name: "小林", selectable: false)]
        #expect(WeChatSearch.candidate(rows, for: draft) == nil)
        #expect(WeChatSearch.candidate([rows[0], rows[2]], for: draft) == nil)
        #expect(WeChatSearch.candidate([rows[0], rows[1]], for: draft) == 1)
    }
}
