import Foundation

/// A new local file is in scope only for a direct, unambiguous request.
/// Neither a model response nor a browser page goes through this parser.
public struct SourceDocument: Equatable, Sendable {
    public let original: String
    public let lookup: String
    public let plain: Bool
    public let id: UUID
    public var nonce: String { id.uuidString.lowercased().replacingOccurrences(of: "-", with: "") }
    public var filename: String { "Skydiving-\(id.uuidString)." + (plain ? "txt" : "docx") }

    public static func parse(_ raw: String) -> Self? {
        guard raw.count <= 360, !raw.hasSuffix("?"), !raw.hasSuffix("？"),
              raw.unicodeScalars.allSatisfy({ ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) })
        else { return nil }
        // Dictation can omit the comma between the fact and the output.
        let output = ["整理成", "写成", "整理为", "生成", "保存为"].compactMap { raw.range(of: $0)?.lowerBound }.min()
        guard let cut = [raw.firstIndex(where: { "，,？?。".contains($0) }), output].compactMap({ $0 }).min() else { return nil }
        let lookup = String(raw[..<cut]).trimmingCharacters(in: .whitespaces)
        let lower = lookup.lowercased()
        let heads = ["查一下", "查一查", "查询", "搜一下", "搜索", "检索", "查找", "look up ", "find ", "search for "]
        let query = lower.hasPrefix("请") ? String(lower.dropFirst()) : lower
        guard let head = heads.first(where: { query.hasPrefix($0) }), lookup.count <= 180,
              query.dropFirst(head.count).filter({ $0.isLetter || $0.isNumber }).count >= 2,
              SearchPlan.validTerm(lookup),
              lookup.allSatisfy({ $0.isLetter || $0.isNumber || " -·".contains($0) }),
              !["保存", "上传", "下载", "不要", "不必", "不用", "不许", "禁止", "别帮", "请勿", "只读", "如果",
                "预览", "草稿", "发送", "发给", "删除", "替换", "覆盖", "打开", "密码", "验证码", "密钥", "登录",
                "do not", "never ", "without ", "only ", "password", "token", "send ", "delete ", "save "]
                .contains(where: lower.contains) else { return nil }
        let tail = raw[cut...].lowercased().filter { !" ，,？?。.!！".contains($0) }
        for (kind, plain) in [("word文档", false), ("word", false), ("docx", false), ("txt文件", true), ("txt", true), ("文本文件", true)] {
            for start in ["整理成", "写成", "整理为", "生成", "保存为"] {
                let prefix = start + kind
                guard tail.hasPrefix(prefix) else { continue }
                let rest = String(tail.dropFirst(prefix.count))
                for place in ["保存到下载文件夹", "存到下载文件夹", "保存到下载目录", "保存到downloads"] {
                    for end in ["注明来源", "标明来源", "附上来源", "附来源", "注明出处"] {
                        if rest == place + end || rest == "并" + place + end || rest == place + "并" + end || rest == end + place {
                            return Self(original: raw, lookup: lookup, plain: plain, id: UUID())
                        }
                    }
                }
            }
        }
        for (kind, plain) in [("aworddocument", false), ("adocx", false), ("atxtfile", true)] {
            for start in ["saveas", "saveitas", "andsaveitas"] {
                for end in ["andcitethesource", "withthesource", "withsources"] where tail == start + kind + "indownloads" + end {
                    return Self(original: raw, lookup: lookup, plain: plain, id: UUID())
                }
            }
        }
        return nil
    }

    /// A four-digit quote cannot be a prefix of a longer identifier. Look
    /// for a later valid match if the first occurrence has a bad boundary.
    private static func contains(_ needle: String, in text: String) -> Bool {
        guard !needle.isEmpty else { return false }
        var start = text.startIndex
        while start < text.endIndex, let range = text.range(of: needle, range: start..<text.endIndex) {
            let left = needle.first?.isNumber == true && range.lowerBound > text.startIndex
                && text[text.index(before: range.lowerBound)].isNumber
            let right = needle.last?.isNumber == true && range.upperBound < text.endIndex && text[range.upperBound].isNumber
            if !left && !right { return true }
            start = text.index(after: range.lowerBound)
        }
        return false
    }

    /// A quote may wrap over several static text nodes. Ignore differences
    /// in whitespace, not changes to words, punctuation or digits.
    public func body(candidate: String, page: URL, visible: String) -> String? {
        guard candidate.count <= 256, SearchOrigin.page(page.absoluteString) == page,
              candidate.unicodeScalars.allSatisfy({ ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) })
        else { return nil }
        let parts = candidate.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2 else { return nil }
        let answer = parts[0], excerpt = parts[1]
        guard (1...64).contains(answer.count), (8...180).contains(excerpt.count), excerpt.count >= answer.count + 3,
              answer.contains(where: { $0.isLetter || $0.isNumber }), Self.contains(answer, in: excerpt),
              !["@", "<", ">", "://", "www.", "密码", "验证码", "passcode", "password"].contains(where: excerpt.lowercased().contains)
        else { return nil }
        if ["哪年", "哪一年", "几年", "what year", "which year"].contains(where: lookup.lowercased().contains) {
            let years = excerpt.split(whereSeparator: { !$0.isNumber }).filter { $0.count == 4 }
            guard answer.count == 4, answer.utf8.allSatisfy({ (48...57).contains($0) }),
                  years.count == 1, String(years[0]) == answer, excerpt.contains(where: \.isLetter),
                  !["copyright", "©", "版权所有"].contains(where: excerpt.lowercased().contains) else { return nil }
        }
        func compact(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        guard visible.utf8.count <= 100_000, Self.contains(compact(excerpt), in: compact(visible)) else { return nil }
        return [
            lookup,
            tr("答案　", "Answer  ") + answer,
            tr("页面原文　", "Source excerpt  ") + excerpt,
            tr("来源　", "Source  ") + page.absoluteString
        ].joined(separator: "\n\n")
    }
}

/// Keep a bounded tail of visible text. A page can change in place without
/// changing its URL, so verify matching nodes again before returning a body.
public struct SourceTextBuffer<Node> {
    public enum Result: Equatable {
        case searching, changed, verified(String)
    }
    private let document: SourceDocument
    private let candidate: String
    private let page: URL
    private var nodes = [(Node, String)]()
    private var bytes = 0
    private var finished = false

    public init(document: SourceDocument, candidate: String, page: URL) {
        self.document = document
        self.candidate = candidate
        self.page = page
    }

    public mutating func append(_ node: Node, text: String, read: (Node) -> String?) -> Result {
        guard !finished else { return .changed }
        guard !text.isEmpty, text.utf8.count <= 8192 else { finished = true; return .changed }
        bytes += text.utf8.count + 1
        guard bytes <= 96_000 else { finished = true; return .changed }
        nodes.append((node, text))
        // At most 180 nonempty nodes can contribute to a 180-character quote.
        if nodes.count > 180 { nodes.removeFirst() }
        let content = nodes.map { $0.1 }.joined(separator: " ")
        guard let body = document.body(candidate: candidate, page: page, visible: content) else { return .searching }
        finished = true
        var reread = ""
        for (original, value) in nodes.reversed() {
            guard read(original) == value else { return .changed }
            reread = value + " " + reread
            if document.body(candidate: candidate, page: page, visible: reread) == body { return .verified(body) }
        }
        return .changed
    }
}

/// The live caller consumes this value on the first terminal event.
/// An old terminal entry in a published task list cannot start an export.
public struct SourceBinding: Equatable, Sendable {
    public let document: SourceDocument
    public let session: String
    public private(set) var taskID: String?
    public init(_ document: SourceDocument, session: String) {
        self.document = document
        self.session = session
    }
    public mutating func matches(_ update: TaskUpdated, session current: String?) -> Bool {
        guard session == current, !session.isEmpty, update.source_request == document.nonce,
              update.startedByUser, update.lane_id == nil, update.revision_id == nil,
              update.title == document.lookup, !update.task_id.isEmpty else { return false }
        if taskID == nil && update.state == "active" { taskID = update.task_id }
        return taskID == update.task_id
    }
}
