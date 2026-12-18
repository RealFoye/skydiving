import Foundation

/// This reader renders a subset of *text* in native controls. Never gives
/// HTML to a web view, executes scripts, resolves entities over a network,
/// follows links, or turns page text into actions.
public struct SearchPage {
    public static let byteLimit = 2 * 1024 * 1024
    private let nodes: [Part]

    public init?(data: Data) {
        guard !data.isEmpty, data.count <= Self.byteLimit, let text = String(data: data, encoding: .utf8),
              !text.utf8.contains(0) else { return nil }
        var reader = Reader(bytes: Array(text.utf8))
        guard let root = reader.parse() else { return nil }
        nodes = root.descendants()
        guard !nodes.contains(where: { $0.tag == "meta" && ($0["http-equiv"].lowercased() == "refresh" ||
            (!$0["charset"].isEmpty && !["utf8", "utf-8"].contains($0["charset"].lowercased()))) }) else { return nil }
    }

    /// Resolve an unambiguous GET form. The page can select only a checked
    /// search path and one search key. No hidden values or submit overrides.
    public func form(on source: URL) -> SearchForm? {
        guard SearchOrigin.page(source.absoluteString) == source, !nodes.contains(where: { $0.tag == "base" }) else { return nil }
        let forms = nodes.filter { $0.tag == "form" && !$0.hidden }
        var candidates: [SearchForm] = []
        for form in forms {
            let parts = form.descendants()
            let fields = parts.filter { $0.tag == "input" && ["", "text", "search"].contains($0["type"].lowercased()) }
            let purpose = [form["role"], form["id"], form["action"]] + fields.flatMap { [$0["type"], $0["name"], $0["placeholder"]] }
            guard purpose.contains(where: { $0.lowercased().contains("search") || $0.contains("搜索") || $0.contains("搜尋") }) else { continue }
            guard form.closed, fields.count == 1, let field = fields.first, !field.hidden, !field.has("readonly"), !field.has("disabled"),
                  Self.siteField(form: form, field: field),
                  ["get", ""].contains(form["method"].lowercased()), !form.has("target"),
                  form.ordinary && parts.allSatisfy({ node in
                      guard node.ordinary, !["form", "select", "textarea", "object"].contains(node.tag) else { return false }
                      if node === field { return true }
                      if node.tag == "input" || node.tag == "button" {
                          return !node.has("name") && (node["type"].lowercased() == "submit" || node.tag == "button" && !node.has("type"))
                      }
                      return true
                  }), let checked = SearchOrigin.form(form["action"], from: source, name: field["name"]) else { return nil }
            candidates.append(checked)
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    private static func siteField(form: Part, field: Part) -> Bool {
        let keys = ["title", "id", "class", "name", "aria-label", "placeholder", "autocomplete", "inputmode"]
        let values = keys.flatMap { [form[$0], field[$0]] }
        guard values.allSatisfy({ $0.utf8.count <= 320 }) else { return false }
        let text = values.joined(separator: " ").precomposedStringWithCompatibilityMapping
        return !text.searchMatches(#"地址栏|網址列|浏览器|密[码碼]|口令|验证码|驗證碼|登录|登入|百度|谷歌|必应|必應|搜狗|address[ _-]?bar|location[ _-]?bar|omnibox|password|passcode|login|credential|baidu|google|bing|sogou|duckduckgo|\b(?:otp|pin|url|email)\b"#)
    }

    public struct Extract: Equatable, Sendable {
        public let title: String
        public let excerpt: String
    }

    /// A URL and page title alone are insufficient. Require a single visible
    /// result's heading, real link and separate excerpt, with the requested
    /// term in that row. A result link is evidence only; it is never loaded.
    public func firstResult(for term: String, source: URL, onSite: Bool) -> Extract? {
        guard SearchPlan.validTerm(term) else { return nil }
        let needle = Self.folded(term)
        guard !needle.isEmpty else { return nil }
        let headings = nodes.filter { !$0.hidden && ["title", "h1"].contains($0.tag) }.prefix(8).map { $0.text }
        guard !headings.isEmpty, !headings.contains(where: {
            $0.searchMatches(#"验证码|安全验证|人机验证|请先登录|需要登录|登入驗證|captcha|sign[ -]?in|log[ -]?in|access denied|verify you|forbidden|no results|无搜索结果|没有找到"#)
        }) else { return nil }
        let echo = headings.contains { Self.folded($0).contains(needle) }
        let generic = headings.contains { $0.lowercased().searchMatches(#"^(?:搜索结果|检索结果|搜尋結果|查询结果|search results?)$"#) }
        guard echo || onSite && generic else { return nil }
        for row in nodes.lazy.filter({ $0.row && !$0.hidden }).prefix(50) {
            let parts = row.descendants().filter { !$0.hidden }
            guard row.closed, !parts.contains(where: { $0.row || $0.advertisement || $0.tag == "form" }),
                  !row.advertisement else { continue }
            let headings = parts.filter { ["h2", "h3", "h4"].contains($0.tag) || $0.hasClass(["title", "result-title", "search-title"]) }
            guard let heading = headings.first, heading.closed, let link = (heading.tag == "a" ? heading :
                heading.descendants().first(where: { $0.tag == "a" && !$0.hidden }) ?? parts.first(where: {
                    $0.tag == "a" && $0.descendants().contains(where: { $0 === heading })
                })) else { continue }
            let href = link["href"]
            guard link.closed, href.utf8.count <= 4096, !href.isEmpty, !href.hasPrefix("#"), !href.hasPrefix("//"), !href.contains("\\"),
                  let target = URL(string: href, relativeTo: source)?.absoluteURL,
                  let scheme = target.scheme?.lowercased(), ["https", "http"].contains(scheme),
                  target.host != nil, target.user == nil, target.password == nil,
                  !onSite || (scheme == "https" && target.host?.lowercased() == source.host && (target.port ?? 443) == 443) else { continue }
            let title = heading.text
            guard (1...200).contains(title.count), Self.safeText(title) else { continue }
            for summary in parts where summary.summary && summary.closed {
                let excerpt = String(summary.text.prefix(420)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard excerpt.count >= 6, Self.safeText(excerpt), title != excerpt,
                      Self.folded(title).contains(needle) || Self.folded(excerpt).contains(needle) else { continue }
                return Extract(title: title, excerpt: excerpt)
            }
        }
        return nil
    }

    private static func folded(_ value: String) -> String {
        value.precomposedStringWithCompatibilityMapping.lowercased().filter { !$0.isWhitespace }
    }

    private static func safeText(_ text: String) -> Bool {
        !text.unicodeScalars.contains { [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }
    }

    private final class Part {
        let tag: String
        let attrs: [String: String]
        var children: [Part] = []
        var closed = false
        let fragment: String
        let hidden: Bool
        let classes: Set<String>

        init(_ tag: String, attrs: [String: String] = [:], text: String = "", hidden: Bool = false) {
            self.tag = tag
            self.attrs = attrs
            fragment = text
            classes = Set((attrs["class"] ?? "").lowercased().split(whereSeparator: \.isWhitespace).map(String.init))
            let style = (attrs["style"] ?? "").lowercased().filter { !$0.isWhitespace }
            self.hidden = hidden || attrs["hidden"] != nil || attrs["inert"] != nil || attrs["aria-hidden"]?.lowercased() == "true" ||
                !classes.isDisjoint(with: ["hidden", "hide", "sr-only", "invisible", "d-none", "visually-hidden"]) ||
                ["display:none", "visibility:hidden", "opacity:0", "font-size:0", "clip:", "left:-"].contains(where: style.contains)
        }
        subscript(_ key: String) -> String { attrs[key] ?? "" }
        func has(_ name: String) -> Bool { attrs[name] != nil }
        func hasClass(_ names: Set<String>) -> Bool { !classes.isDisjoint(with: names) }
        var ordinary: Bool { !attrs.keys.contains { $0.hasPrefix("on") || $0.hasPrefix("form") } }
        var row: Bool {
            tag == "article" || hasClass(["result", "result-op", "c-container", "b_algo", "search-item", "result-item", "search-result",
                                           "searchresult", "search-result-item", "result_item", "search_item", "g", "mjjyud"])
        }
        var advertisement: Bool {
            hasClass(["ad", "ads", "sponsored", "advertisement", "ec-tuiguang", "b_ad", "ad-container"]) || has("data-ad")
        }
        var summary: Bool {
            tag == "p" || hasClass(["c-abstract", "b_caption", "vwic3b", "snippet", "abstract", "summary", "desc",
                                      "result-summary", "search-summary", "description", "result-snippet"]) ||
                classes.contains { $0.hasPrefix("content-right_") || $0.hasPrefix("cos-line-clamp-") }
        }
        func descendants() -> [Part] {
            var out: [Part] = [], todo = Array(children.reversed())
            while let item = todo.popLast() {
                if !item.tag.isEmpty { out.append(item) }
                todo.append(contentsOf: item.children.reversed())
            }
            return out
        }
        var text: String {
            var out = "", todo = Array(children.reversed())
            while let node = todo.popLast(), out.utf8.count < 4096 {
                if node.hidden { continue }
                if node.tag.isEmpty { out += node.fragment }
                else if ["p", "div", "li", "br"].contains(node.tag) { out += " " }
                todo.append(contentsOf: node.children.reversed())
            }
            return out.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
    }

    /// Bounded byte scanner. No HTML engine, regex over whole responses,
    /// URL/resource loading, CSS execution, recursive decoding or XML DTDs.
    private struct Reader {
        let bytes: [UInt8]
        var i = 0
        var count = 0
        private static let empty: Set<String> = ["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"]
        private static let ignore: Set<String> = ["script", "style", "template", "noscript", "svg", "math", "iframe", "textarea", "object", "xmp", "canvas"]
        private var current: UInt8 { i < bytes.count ? bytes[i] : 0 }
        private static func lower(_ c: UInt8) -> UInt8 { (65...90).contains(c) ? c + 32 : c }
        private func at(_ ascii: [UInt8]) -> Bool {
            guard i + ascii.count <= bytes.count else { return false }
            return ascii.indices.allSatisfy { Self.lower(bytes[i + $0]) == ascii[$0] }
        }
        private mutating func skip(until end: String) -> Bool {
            let needle = Array(end.utf8)
            while i < bytes.count {
                if current == needle[0], at(needle) { i += needle.count; return true }
                i += 1
            }
            return false
        }
        private mutating func spaces() { while i < bytes.count, current <= 32 { i += 1 } }
        private mutating func name() -> String? {
            let start = i
            while current > 32, ![47, 60, 61, 62, 34, 39].contains(current) { i += 1 }
            guard i > start, i - start < 128 else { return nil }
            return String(decoding: bytes[start..<i], as: UTF8.self).lowercased()
        }
        private mutating func value(discard: Bool) -> String? {
            let quoted = current == 34 || current == 39
            let quote = current
            if quoted { i += 1 }
            let start = i
            while i < bytes.count, quoted ? current != quote : current > 32 && current != 62 { i += 1 }
            guard i - start <= 65_536, !quoted || current == quote else { return nil }
            let result = discard ? "" : Self.decoded(bytes[start..<i])
            if quoted { i += 1 }
            return result
        }
        private static func decoded(_ bytes: ArraySlice<UInt8>) -> String {
            guard bytes.contains(38) else { return String(decoding: bytes, as: UTF8.self) }
            let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "hellip": "…"]
            var p = bytes.startIndex, output: [UInt8] = []
            while p < bytes.endIndex {
                if bytes[p] == 38, let end = bytes[(p + 1)...].prefix(12).firstIndex(of: 59) {
                    let key = String(decoding: bytes[(p + 1)..<end], as: UTF8.self)
                    var replacement = named[key]
                    if key.hasPrefix("#") {
                        let hex = key.hasPrefix("#x") || key.hasPrefix("#X")
                        if let n = UInt32(key.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10), let scalar = UnicodeScalar(n) {
                            replacement = String(scalar)
                        }
                    }
                    if let replacement {
                        output.append(contentsOf: replacement.utf8)
                        p = end + 1
                        continue
                    }
                }
                output.append(bytes[p])
                p += 1
            }
            return String(decoding: output, as: UTF8.self)
        }
        mutating func parse() -> Part? {
            let root = Part("root")
            var stack = [root]
            while i < bytes.count {
                count += 1
                guard count <= 60_000, stack.count <= 64, let parent = stack.last else { return nil }
                if current != 60 {
                    let start = i
                    while i < bytes.count, current != 60 { i += 1 }
                    if !parent.hidden, i > start {
                        parent.children.append(Part("", text: Self.decoded(bytes[start..<i])))
                    }
                    continue
                }
                if at([60, 33, 45, 45]) { guard skip(until: "-->") else { return nil }; continue }
                if at([60, 33]) || at([60, 63]) { guard skip(until: ">") else { return nil }; continue }
                i += 1
                if current == 47 {
                    i += 1
                    guard let tag = name(), skip(until: ">") else { return nil }
                    if let index = stack.lastIndex(where: { $0.tag == tag }), index > 0 {
                        stack[index].closed = true
                        stack.removeSubrange(index...)
                    }
                    continue
                }
                guard let tag = name() else { return nil }
                var attributes: [String: String] = [:]
                spaces()
                while current != 62 && current != 47 {
                    guard let key = name(), attributes.count < 80, attributes[key] == nil else { return nil }
                    spaces()
                    if current == 61 {
                        i += 1
                        spaces()
                        // Never retain form defaults (including hidden values),
                        // credentials, handlers or inline executable content.
                        let discard = key == "value" || key.hasPrefix("on")
                        guard let attr = value(discard: discard) else { return nil }
                        attributes[key] = attr
                    } else { attributes[key] = "" }
                    spaces()
                }
                let selfClosing = current == 47
                if selfClosing { i += 1 }
                guard current == 62 else { return nil }
                i += 1
                if Self.ignore.contains(tag) {
                    if !selfClosing && !skip(until: "</" + tag + ">") { return nil }
                    continue
                }
                let node = Part(tag, attrs: attributes, hidden: parent.hidden || parent.advertisement)
                parent.children.append(node)
                if !Self.empty.contains(tag), !selfClosing { stack.append(node) }
            }
            return root
        }
    }
}
