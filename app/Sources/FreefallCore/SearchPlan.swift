import Foundation

/// User-owned search terms. An unresolved origin is an editing state, never
/// permission to pick a convenient search engine.
public struct SearchPlan: Equatable, Sendable {
    public enum Destination: String, CaseIterable, Sendable {
        case undecided, site, baidu, bing, google
        public var endpoint: String? {
            switch self {
            case .baidu: return "https://www.baidu.com/s"
            case .bing: return "https://www.bing.com/search"
            case .google: return "https://www.google.com/search"
            case .site, .undecided: return nil
            }
        }
    }
    public enum Output: String, CaseIterable, Sendable { case read, word, text }
    public var destination: Destination
    public var site: String
    public var queries: [String]
    public var output: Output
    public static let maximum = 8

    public init(destination: Destination = .undecided, site: String = "", queries: [String] = [""], output: Output = .read) {
        self.destination = destination
        self.site = site
        self.queries = queries
        self.output = output
    }

    public var source: URL? {
        if destination == .site { return SearchOrigin.page(site) }
        return destination.endpoint.flatMap(URL.init(string:))
    }

    public static func validTerm(_ value: String) -> Bool {
        guard !value.isEmpty, value.unicodeScalars.count <= 180, value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              value.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }),
              value.unicodeScalars.allSatisfy({ ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) })
        else { return false }
        let forbidden = #"https?://|(?:secret|password|passwd|otp|pin|token|api[_ -]?key|access[_ -]?key)\s*[:=]|(?:密码|密碼|口令|验证码|驗證碼|密钥)\s*(?:为|是|[：:=])|(?:^|\s)sk-[\w-]{12,}"#
        return !value.searchMatches(forbidden) && !value.searchMatches(#"@|\\|(?:bearer|cookie:|authorization:|-----begin|javascript:|file:|data:)|(?:passcode|secret|password|token|otp|pin)\s*："#)
    }

    public var valid: Bool {
        (1...Self.maximum).contains(queries.count) && source != nil && queries.allSatisfy(Self.validTerm) &&
        Set(queries.map { $0.lowercased() }).count == queries.count && (destination == .site || site.isEmpty)
    }

    public func identical(to other: SearchPlan) -> Bool {
        destination == other.destination && output == other.output && site.utf8.elementsEqual(other.site.utf8) &&
        queries.count == other.queries.count && zip(queries, other.queries).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }
}

public struct SearchIntent: Equatable, Sendable {
    public let plan: SearchPlan
    /// Never replace a named browser / signed-in window silently.
    public let requiresPublicChoice: Bool
    /// A clause was ambiguous or unsafe. Discard the guessed terms and
    /// require the user to restate each independent read-only search.
    public let needsTerms: Bool
    public let fixedSite: Bool

    public init(plan: SearchPlan = .init(), requiresPublicChoice: Bool = false, needsTerms: Bool = false, fixedSite: Bool = false) {
        self.plan = plan
        self.requiresPublicChoice = requiresPublicChoice
        self.needsTerms = needsTerms
        self.fixedSite = fixedSite
    }

    /// A site request can never turn into a search-engine request. Creating
    /// a new plan is the only way to change an explicitly named destination.
    public func permits(_ edited: SearchPlan, chosePublic: Bool) -> Bool {
        guard edited.valid, !requiresPublicChoice || chosePublic,
              plan.destination == .undecided || plan.destination == edited.destination else { return false }
        return !fixedSite || plan.site.utf8.elementsEqual(edited.site.utf8)
    }

    private static let quotation = #"“[^”]*”|「[^」]*」|『[^』]*』|"[^"]*"|‘[^’]*’|(?<![a-z])'[^']*'(?![a-z])"#
    private static let urlPattern = #"https?://[a-z0-9_~:/?#\[\]@!$&'()*+%.,=\-]+"#
    private static let sitePattern = #"官网|官網|官方网站|官方網站|站内|站內|校网|校網|网站|網站|网页|網頁|本(?:站|页)|当前(?:页面|站点|窗口|标签)|这个(?:页面|站点|窗口|标签)|原窗口|https?://|(?:[a-z0-9-]+\.)+(?:edu|gov|cn|org|com|net)(?![a-z])|\b(?:on|within|inside|at)\s+(?:this|the|our|current)\s+(?:(?:school['’]?s?|university|official|current|college)\s+){0,3}(?:website|site|page)\b|\b(?:search this (?:website|site) for|site search|on[- ]site|official (?:website|site))\b"#
    private static let marker = #"搜索(?!结果|結果|框|栏|欄|按钮|按鈕|引擎|页|頁)|搜寻|搜尋|检索(?!结果|結果)|檢索(?!结果|結果)|搜一搜|搜(?!索|尋|寻|狗)|找一下|找一找|查一下|查一查|查找|查询|查詢|查(?!询|詢|找|收|看|阅|閱|到|得|完|证|證)|百度一下|谷歌一下|\b(?:search(?:ing)?(?!\s+(?:results?|box|engine|page|bar|button)\b)|look up|find)\b"#
    private static let browser = #"Safari|Chrome|Firefox|Edge\b|Brave|火狐|谷歌浏览器|原窗口|当前窗口|当前标签|这个窗口|这个标签|已登录|登录态|登入|已打开|existing (?:window|tab)|current (?:window|tab)|signed[- ]in|logged[- ]in"#
    private static let document = #"(?<![a-z])(?:word|docx|txt|textedit)(?![a-z])|沃德文档|文本编辑|文本文档|纯文本|純文字|text file|(?:写|填|记|存|保存|放|整理|写入|录入)[^，,；;。]{0,10}文档"#
    private static let forbidden = #"不要|不许|(?<!分)别(?:搜|查|找|打开|写|用)|取消|不必|不用|发给|发送给|群发|上传|转发|发邮件|下载|付款|支付|删除|清空|覆盖|替换|原有|现有|已有|旧的|原来(?:的)?文档|当前(?:的)?文档|剪贴板|密码是|验证码是|\b(?:do not|don't|cancel|delete|replace|overwrite|upload|email|send|download|existing document|existing word|clipboard)\b"#

    /// Operates only on direct user text. Quoted data and URL paths cannot
    /// supply verbs, destinations, output types or extra operations.
    public static func parse(_ raw: String) -> SearchIntent? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let oversized = text.utf8.count > 16_000
        let input = oversized ? String(text.prefix(4000)) : text
        let plain = input.searchMask(quotation)
        let masked = plain.searchMask(urlPattern)
        let verbs = masked.searchRanges(marker)
        let before = verbs.first.map { (input as NSString).substring(to: $0.location) } ?? input
        let sites = before.searchRanges(urlPattern)
        let header = before.searchMask(urlPattern)
        let hasDocument = masked.searchMatches(document)
        let engines: [(SearchPlan.Destination, String)] = [
            (.baidu, #"百度|\bbaidu\b"#),
            (.bing, #"必应|必應|\bbing\b"#),
            (.google, #"谷歌(?!浏览器)|\bgoogle\b(?!\s+chrome)"#)
        ]
        let prefix = verbs.first.map { (masked as NSString).substring(to: NSMaxRange($0)) } ?? masked
        var chosen = engines.compactMap { prefix.searchMatches($0.1) ? $0.0 : nil }
        // Also allow "search Baidu for ..." when the engine follows the verb.
        if chosen.isEmpty, masked.searchMatches(#"\bsearch(?:ing)?\s+(?:baidu|bing|google)\s+for\b"#) {
            chosen = engines.compactMap { masked.searchMatches($0.1) ? $0.0 : nil }
        }
        // A find-in-page request belongs to the original window. Do not
        // promote the visible page to a whole-site public query.
        let localPage = header.searchMatches(#"本页|本頁|(?:这个|這個|当前|當前|此)(?:页面|頁面|网页|網頁)"#)
        if localPage && sites.isEmpty && !header.searchMatches(#"官网|官網|站内|站內|网站|網站|本站"#) &&
            chosen.isEmpty && !hasDocument { return nil }
        let namedSite = !sites.isEmpty || header.searchMatches(sitePattern) ||
            chosen.isEmpty && masked.searchMatches(sitePattern)
        let explicitBrowser = masked.searchMatches(browser)
        let unknown = prefix.searchMatches(#"搜狗|夸克|360(?:搜索)?|DuckDuckGo|Yandex|Yahoo"#)
        guard !verbs.isEmpty, namedSite || !chosen.isEmpty || unknown || hasDocument || explicitBrowser else { return nil }
        // Preserve a literal document or message whose *body* mentions a search.
        if prefix.searchMatches(#"(?:输入|键入|内容是|内容为|消息是|正文为|type the words|literal text)\s*[：:]?"#),
           !prefix.searchMatches(#"然后|接着|之后|再|then"#) { return nil }
        let site = sites.count == 1 ? (before as NSString).substring(with: sites[0]).trimmingCharacters(in: CharacterSet(charactersIn: ",.")) : ""
        let validatedSite = SearchOrigin.page(site)?.absoluteString
        let output: SearchPlan.Output = !hasDocument ? .read :
            (masked.searchMatches(#"TXT|TextEdit|文本编辑|文本文档|纯文本|純文字|text file"#) ? .text : .word)
        let laterEngines = engines.filter { masked.searchMatches($0.1) && !chosen.contains($0.0) }
        let unclear = oversized || unknown || chosen.count > 1 || sites.count > 1 ||
            (!site.isEmpty && validatedSite == nil) || masked.searchMatches(forbidden) ||
            (namedSite && !chosen.isEmpty) || verbs.count > SearchPlan.maximum ||
            (!laterEngines.isEmpty && verbs.count > 1) ||
            (output == .text && masked.searchMatches(#"(?<![a-z])(?:word|docx)(?![a-z])"#))
        var terms: [String] = []
        let list = verbs.count == 1 && masked.searchMatches(#"依次|分别|分別|逐个|逐项|各自|分别是|两次|这两个|这两项|each of|separately"#)
        if !unclear {
            for (i, verb) in verbs.enumerated() {
                let end = i + 1 < verbs.count ? verbs[i + 1].location : (input as NSString).length
                let segment = (input as NSString).substring(with: NSRange(location: NSMaxRange(verb), length: end - NSMaxRange(verb)))
                let shortVerb = ["搜", "查"].contains((input as NSString).substring(with: verb))
                guard let queries = term(segment, shortVerb: shortVerb, isLast: i + 1 == verbs.count, splitList: list, hasOutput: hasDocument || masked.searchMatches(#"写成.{0,5}报告"#)),
                      queries.allSatisfy(SearchPlan.validTerm), terms.count + queries.count <= SearchPlan.maximum else {
                    terms.removeAll()
                    break
                }
                terms.append(contentsOf: queries)
            }
        }
        let scope: SearchPlan.Destination = namedSite ? .site : (chosen.count == 1 ? chosen[0] : .undecided)
        let plan = SearchPlan(destination: scope, site: validatedSite ?? "", queries: terms.isEmpty ? [""] : terms, output: output)
        return SearchIntent(plan: plan, requiresPublicChoice: explicitBrowser || unknown,
                            needsTerms: terms.isEmpty, fixedSite: validatedSite != nil)
    }

    private static func term(_ raw: String, shortVerb: Bool, isLast: Bool, splitList: Bool, hasOutput: Bool) -> [String]? {
        guard raw.utf8.count <= 1500, !raw.searchMatches(#"\s{24}"#) else { return nil }
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,；;。！？!?:："))
        var s = raw.trimmingCharacters(in: trim)
        if shortVerb { s = s.searchRemoving(#"^下(?![周学月年午一个载半旬届班雨])"#) }
        s = s.searchRemoving(#"^(?:一下子|一下|关键词(?:是|为)?|關鍵詞|关键字|内容为|(?:baidu|google|bing|(?:the|this|our|current)\s+(?:(?:school|university|official|current|college)\s+){0,3}(?:website|site|page))\s+for\b|(?:again\s+)?for\b)\s*[：:]?\s*"#)
        if !isLast {
            s = s.searchRemoving(#"(?:[\s，,；;。]*)(?:(?:然后再|接着再|然后|接着|之后|随后|再|还要|也|又|并且|并|最后|and then|then|and)\s*)?(?:(?:用|通过|在)?(?:百度|必应|必應|谷歌|baidu|google|bing|本站|官网|站内|当前网站)(?:上|里)?\s*)?$"#)
        }
        let mask = s.searchMask(quotation)
            .replacingOccurrences(of: "寫", with: "写").replacingOccurrences(of: "進", with: "进")
            .replacingOccurrences(of: "檢", with: "检").replacingOccurrences(of: "尋", with: "索")
            .replacingOccurrences(of: "結", with: "结").replacingOccurrences(of: "將", with: "将")
        let write = #"[，,；;。\s]*(?:然后|接着|之后|并且|并|先|再|也|都|一并|一起|把|将|并把|再把|然后把|然后将|再将|把两个|把这些|把两次|and then|and|then)?\s*(?:把|将)?(?:第[一1]个|两个|两次|本次|这些|对应的|所有|第一个搜索)?(?:搜索|检索|查询|查到的)?(?:结果|内容|信息|资料|摘要|答案)?(?:和摘要|和来源|的摘要)?(?:也|都|一并|一起|分别)?(?:写(?:入|到|道|进|进去|下|在|至|上|成)|记(?:到|下|入)|填(?:到|入|进)|保存|存到|放(?:在|到|入|进)|整理(?:到|成|进|在)|做成|复制到|粘贴到|新建|创建|生成(?:一份|一个)?(?:新的?)?(?:word|txt|文档)|\b(?:write|save|put|append|record|copy|create)\b)"#
        if hasOutput, let r = mask.searchRanges(write).first {
            s = (s as NSString).substring(to: r.location)
        }
        s = s.trimmingCharacters(in: trim)
        s = s.searchRemoving(#"\s+(?:on|within|inside|at)\s+(?:(?:this|the|our|current)\s+)?(?:(?:school['’]?s?|university|official|current|college)\s+){0,3}(?:website|site|page)\s*$"#)
        let quote = s.searchRanges(quotation)
        if quote.count == 1 && quote[0].location == 0 && quote[0].length == (s as NSString).length {
            return [String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)]
        }
        if quote.count > 1 {
            let list = s.searchMask(quotation).searchRemoving(#"·+|[\s、，,]|和|及|与|以及|还有|\band\b"#)
            guard list.isEmpty else { return nil }
            return quote.map { r in
                String((s as NSString).substring(with: r).dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if (splitList || s.contains("、") || s.searchMatches(#"^.[和].$"#)) && s.searchMatches(#"^(?:[^\s、，,和]{1,30}[和、]){1,7}[^\s、，,和]{1,30}$"#) {
            return s.components(separatedBy: CharacterSet(charactersIn: "和、"))
        }
        guard !s.searchMatches(#"[,，；;]|(?:然后|接着|同时|并且|再把|然后再|打开|点击|写进|也写|借助|写到|写入|写在|将它|并把)|[“”「」『』"]|\b(?:and then|click|then|open|visit|afterwards)\b"#) else { return nil }
        return [s]
    }
}

extension String {
    func searchMatches(_ pattern: String) -> Bool {
        range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
    func searchRemoving(_ pattern: String) -> String {
        replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
    }
    func searchRanges(_ pattern: String) -> [NSRange] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        return regex.matches(in: self, range: NSRange(location: 0, length: (self as NSString).length)).map(\.range)
    }
    /// Maintain UTF-16 offsets for regular-expression ranges. A non-whitespace
    /// placeholder prevents a following verb from swallowing a quoted query.
    func searchMask(_ pattern: String) -> String {
        let masked = NSMutableString(string: self)
        for r in searchRanges(pattern).reversed() {
            masked.replaceCharacters(in: r, with: String(repeating: "·", count: r.length))
        }
        return masked as String
    }
}
