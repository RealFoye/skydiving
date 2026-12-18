import Foundation
import Testing
@testable import FreefallCore

@Suite struct SearchPlanTests {
    typealias Target = SearchPlan.Destination
    typealias Output = SearchPlan.Output

    @Test func sharedBilingualCorpus() throws {
        let root = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { parent, _ in parent.deletingLastPathComponent() }
        let file = root.appendingPathComponent("tests/fixtures/public-search.tsv")
        let cases = try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isNewline)
        #expect(cases.count >= 32)
        for row in cases {
            let parts = row.components(separatedBy: "\t")
            try #require(parts.count == 4)
            let input = parts[3], intent = SearchIntent.parse(input)
            switch parts[0] {
            case "none": #expect(intent == nil, "\(input)")
            case "unclear": #expect(intent?.needsTerms == true && intent?.plan.valid == false, "\(input)")
            default:
                #expect(intent?.plan.destination.rawValue == parts[0], "\(input)")
                #expect(intent?.plan.output.rawValue == parts[1], "\(input)")
                #expect(intent?.plan.queries.joined(separator: "|") == parts[2], "\(input)")
            }
        }
    }

    @Test func keepQueriesInUserOrderAndCreateOnlyOneDraft() throws {
        let examples: [(String, Target, [String], Output)] = [
            ("用浏览器百度搜甲写到一个新的Word，再搜乙也写进去", .baidu, ["甲", "乙"], .word),
            ("用百度搜甲写到一个新的 Word 再搜乙也写进去", .baidu, ["甲", "乙"], .word),
            ("用百度搜索「火星」和「金星」，整理到一份新的 Word 文档", .baidu, ["火星", "金星"], .word),
            ("在官网查「甲」再查「乙」，写进同一个文档", .site, ["甲", "乙"], .word),
            ("百度搜甲保存成 TXT，再搜乙也保存进去", .baidu, ["甲", "乙"], .text),
            ("用 Chrome 在当前网站搜索甲和乙，写成一份报告", .site, ["甲", "乙"], .read),
            ("在这个学校官网搜某关键词", .site, ["某关键词"], .read),
            ("在这个学校的网站搜索政策公开", .site, ["政策公开"], .read),
            ("在学校网站依次搜招生简章和录取分数", .site, ["招生简章", "录取分数"], .read),
            ("百度搜索中华人民共和国", .baidu, ["中华人民共和国"], .read),
            ("百度搜上海大学官网", .baidu, ["上海大学官网"], .read),
            ("在“https://school.edu.cn/”中搜索录取分数", .site, ["录取分数"], .read),
            ("在学校官网搜“百度推广”", .site, ["百度推广"], .read),
            ("在 https://school.edu.cn/ 站内搜索录取分数", .site, ["录取分数"], .read),
            ("先在必应查气候变化，然后再查碳排放，写入一个新的 Word", .bing, ["气候变化", "碳排放"], .word),
            ("搜索甲，然后搜索乙，写到新的 Word 文档", .undecided, ["甲", "乙"], .word),
            ("search Baidu for \"Mars\" and \"Venus\", put both in a new Word document", .baidu, ["Mars", "Venus"], .word),
            ("search the official website for scholarships", .site, ["scholarships"], .read),
            ("search Bing for Mars, then search for Venus and put both in a new text file", .bing, ["Mars", "Venus"], .text),
            ("用谷歌搜索「C++ & Swift」，保存为 TXT", .google, ["C++ & Swift"], .text),
            ("在這個學校官網搜尋「入學申請」", .site, ["入學申請"], .read),
            ("請用百度搜尋甲，寫進一份新的 Word，再搜尋乙也寫進去", .baidu, ["甲", "乙"], .word),
            ("在百度搜索甲，先把结果写进一个新的Word文档，然后再去百度搜索乙，把结果也写进去", .baidu, ["甲", "乙"], .word),
            ("search for Mars on this school's website", .site, ["Mars"], .read)
        ]
        for (input, target, terms, output) in examples {
            let intent = try #require(SearchIntent.parse(input), "\(input)")
            #expect(intent.plan.destination == target, "\(input)")
            #expect(intent.plan.queries == terms, "\(input)")
            #expect(intent.plan.output == output, "\(input)")
            #expect(!intent.needsTerms, "\(input)")
        }
    }

    @Test func preserveOrdinaryCommandsAndLiterals() {
        for text in ["搜索甲", "新建 Word 文档", "新建 Word 输入“百度搜甲”", "在新的 Word 文档中输入百度搜甲",
                     "一边在浏览器查竞品价格，一边在 Excel 整理数据，同时在文档里起草摘要",
                     "search for cars", "打开百度", "给微信张三发消息，内容是百度搜甲"] {
            #expect(SearchIntent.parse(text) == nil, "\(text)")
        }
    }

    @Test func ambiguousAndExternalActionsStayInTheLocalEditor() throws {
        for text in ["在本站搜甲，找不到就百度搜乙", "百度搜甲后再用必应搜乙", "百度查甲然后把结果发给乙",
                     "用百度查医保写进已有 Word", "百度搜甲写入 Word 或 TXT", "别用百度搜甲",
                     "在 http://school.edu.cn 搜甲", "在 https://www.school.edu.cn/?token=A 查乙",
                     "在官网搜甲再把结果上传", "搜索甲放入 Word 再删除原来的文档"] {
            let intent = try #require(SearchIntent.parse(text), "\(text)")
            #expect(intent.needsTerms && !intent.plan.valid, "\(text)")
        }
    }

    @Test func namedBrowserNeedsDeliberateSwitchAndSiteCannotBecomeAnEngine() throws {
        let site = try #require(SearchIntent.parse("用 Safari 在本校官网搜索甲"))
        var plan = site.plan
        #expect(site.requiresPublicChoice && !plan.valid)
        plan.site = "https://www.school.edu.cn/"
        #expect(!site.permits(plan, chosePublic: false))
        #expect(site.permits(plan, chosePublic: true))
        plan.destination = .baidu
        plan.site = ""
        #expect(!site.permits(plan, chosePublic: true))
        let explicit = try #require(SearchIntent.parse("在 https://www.school.edu.cn/ 里查甲"))
        var changed = explicit.plan
        #expect(explicit.permits(changed, chosePublic: false))
        changed.site = "https://another.edu.cn/"
        #expect(!explicit.permits(changed, chosePublic: true))
    }

    @Test func boundAndUniqueUnicodeTerms() {
        for bad in ["", "  ", " leading", "hidden\u{202E}suffix", "A\nB", "密码是123456", "abc https://a.org",
                    String(repeating: "e\u{0301}", count: 91)] {
            #expect(!SearchPlan.validTerm(bad))
        }
        #expect(!SearchPlan(destination: .bing, queries: ["甲", "甲"]).valid)
        #expect(!SearchPlan(destination: .baidu, queries: (0..<9).map(String.init)).valid)
        #expect(SearchPlan(destination: .google, queries: ["Swift+UI", "电子邮件的历史"]).valid)
    }
}
