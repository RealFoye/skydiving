import Foundation
import Testing
@testable import FreefallCore

@Suite struct GuideRequestTests {
    @Test func serviceAndClientShareTheSameIntentExamples() throws {
        let root = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { parent, _ in parent.deletingLastPathComponent() }
        let file = root.appendingPathComponent("protocol/guide-requests.tsv")
        let rows = try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isNewline)
        try #require(rows.count >= 107)
        var positive = 0
        for row in rows {
            let fields = row.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            try #require(fields.count == 2 && !fields[1].isEmpty)
            try #require(fields[0] == "guide" || fields[0] == "pass")
            let guide = fields[0] == "guide"
            if guide { positive += 1 }
            #expect(GuideRequest.matches(String(fields[1])) == guide, "\(row)")
        }
        #expect(positive >= 64 && rows.count - positive >= 43)
        print("SKYDIVING_LOCAL_GUIDE_REQUESTS_RAN")
    }

    @Test func contractionsAndNestedPayloadsDoNotChangeTheOuterIntent() {
        for text in ["Open Settings. Don’t click anything.", "Draw a tree.\nDon't do it for me.",
                     "請　僅指導如何使用 Word", "只指引我找到导出选项", "只给步骤，打开浏览器",
                     "告诉我如何搜索「如何画树」", "新建文档。请 先 不 要 实 际 操 作。"] {
            #expect(GuideRequest.matches(text), "\(text)")
        }
        for text in ["", "在 Word 中输入「他说『不要操作』，那我们就停下」", "搜索「别动手，怎么做",
                     #"Type "He said \"Don't click anything.\"" now"#,
                     "搜索『请只指引我』", "请打开当前文档，不要点击其他按钮", "Open Settings. Don't click Save."] {
            #expect(!GuideRequest.matches(text), "\(text)")
        }
    }
}
