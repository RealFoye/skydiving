import Foundation
import Testing
@testable import FreefallCore

@Suite struct SourceDocumentTests {
    let request = "查一下莫高窟是哪一年列入世界遗产的，整理成 Word 文档保存到下载文件夹，注明来源"

    @Test func explicitSingleFactAndDestinationOnly() throws {
        let document = try #require(SourceDocument.parse(request))
        #expect(SourceDocument.parse(request.replacingOccurrences(of: "，", with: ""))?.lookup == document.lookup)
        #expect(document.lookup == "查一下莫高窟是哪一年列入世界遗产的")
        #expect(document.filename.hasSuffix(".docx") && document.nonce.count == 32)
        #expect(document.nonce != SourceDocument.parse(request)?.nonce)
        #expect(SourceDocument.parse("查询首都的名字，写成 TXT 文件保存到下载目录，注明出处")?.plain == true)
        #expect(SourceDocument.parse("Look up what year the bridge opened, save it as a Word document in Downloads and cite the source") != nil)
        for wrong in ["不要" + request, "请预览" + request, request + "然后发给同事", request + "？",
                      "搜索密码，写成Word保存到下载文件夹，注明来源", "搜索天气",
                      "搜索年份，写入已有Word文档，注明来源", "搜索年份，保存到桌面，注明来源",
                      "查一下首都，保存为 Word 文档到 /tmp，注明来源"] {
            #expect(SourceDocument.parse(wrong) == nil)
        }
    }

    @Test func changedTextAtTheSameAddressCannotProduceAReceipt() throws {
        let doc = try #require(SourceDocument.parse(request))
        let url = try #require(URL(string: "https://whc.unesco.org/en/list/440/"))
        let quote = "1987 | Date of Inscription: 1987"
        for change in [false, true] {
            var buffer = SourceTextBuffer<Int>(document: doc, candidate: quote, page: url)
            var reads = [Int]()
            func reread(_ node: Int) -> String? {
                reads.append(node)
                return node == 2 ? (change ? "1991" : "1987") : "Date of Inscription:"
            }
            let first = buffer.append(1, text: "Date of Inscription:", read: reread)
            #expect(first == .searching && reads.isEmpty)
            let second = buffer.append(2, text: "1987", read: reread)
            if change {
                #expect(second == .changed && reads == [2])
            } else {
                guard case .verified(let body) = second else { Issue.record("no verified quote"); return }
                #expect(body.contains("1987") && reads == [2, 1])
            }
            let later = buffer.append(3, text: "1987", read: reread)
            #expect(later == .changed)
        }
    }

    @Test func sourceComesFromTheBrowserNotTheAnswer() throws {
        let document = try #require(SourceDocument.parse(request))
        let url = try #require(URL(string: "https://whc.unesco.org/en/list/440/"))
        let text = "Mogao Caves\nDate of Inscription:\n1987"
        let quote = "1987 | Date of Inscription: 1987"
        let result = try #require(document.body(candidate: quote, page: url, visible: text))
        #expect(result.contains(url.absoluteString) && result.contains("1987"))
        for wrong in ["1988 | Date of Inscription: 1987", "1987 | Copyright 1987", "1987 | Other event: 1987",
                      "1987 | 1987", "1987 | 1987 1988", "1987 | https://fake.org/1987"] {
            #expect(document.body(candidate: wrong, page: url, visible: text) == nil)
        }
        #expect(document.body(candidate: quote, page: url, visible: "1987") == nil)
        #expect(document.body(candidate: quote, page: url, visible: text + "0") == nil)
        #expect(document.body(candidate: quote, page: url, visible: text + "２") == nil)
        #expect(document.body(candidate: quote, page: url, visible: text + "0  " + text) != nil)
        #expect(document.body(candidate: "1987 | 1987 is the year", page: url, visible: "11987 is the year") == nil)
        let stateful = try #require(URL(string: "https://whc.unesco.org/private?token=abc"))
        #expect(document.body(candidate: quote, page: stateful, visible: text) == nil)
    }

    @Test func oldAndUnboundEventsCannotFinishAWrite() throws {
        let doc = try #require(SourceDocument.parse(request))
        var binding = SourceBinding(doc, session: "one")
        var update = TaskUpdated(taskID: "3", state: "done", title: doc.lookup, origin: "user")
        update.source_request = doc.nonce
        let old = binding.matches(update, session: "one")
        #expect(!old)
        update.state = "active"
        let started = binding.matches(update, session: "one")
        #expect(started)
        update.state = "done"
        let other = binding.matches(update, session: "two")
        #expect(!other)
        update.task_id = "4"
        let changed = binding.matches(update, session: "one")
        #expect(!changed)
        update.task_id = "3"
        update.origin = "model"
        let model = binding.matches(update, session: "one")
        #expect(!model)
    }
}
