import Foundation

/// A request to explain the current task, independent of the saved input
/// mode. Match only its visible wording, never a quoted search or payload.
/// The service uses the same examples in protocol/guide-requests.tsv.
public enum GuideRequest {
    private static let opening =
        #"^(?:(?:请问|請問|请你|請你|你能不能|麻烦你|麻煩你|麻烦|麻煩|请|請|能不能|能否|可以|可否|你能|你可以|帮我|幫我)[,。 ]*){0,3}"#
    private static let teaching =
        #"^(?:(?:只|仅|僅)(?:告诉我|告訴我|解释|解釋|说明|說明|教我|给我指引|給我指引"# +
        #"|指引|指导|指導|(?:给|給|提供)(?:我)?(?:步骤|步驟))"# +
        #"|(?:先)?(?:教我|指给我看|指給我看|给我指引|給我指引|指导我|指導我)"# +
        #"|(?:先)?(?:告诉我|告訴我|我只想知道|我想知道|我该|我該|我应该|我應該|我可以|我想问|我想問|解释一下|解釋一下)?"# +
        #"(?!(?:怎么|怎麼|怎样|怎樣)都(?:行|可以|好)(?:[,。;!?]|$))(?:怎么|怎麼|怎样|怎樣|如何|在哪[里裡儿兒]?|哪里可以|哪裡可以))"#
    private static let location =
        #"^(?:指出|指一下|告诉我|告訴我|请问|請問|这个|這個|那个|那個|…)?"# +
        #"[^,;。!?！？]{0,38}(?:按钮|按鈕|选项|選項|工具|功能|菜单|選單|入口|开关|開關|设置|設定|…)"# +
        #"在(?:哪里|哪裡|哪儿|哪兒|哪)(?:呢|啊|呀|吗|嗎)?[?!。！？]*$"#
    private static let action =
        #"^(?:搜|查|用|去|打开|打開|写|寫|输入|輸入|点击|點擊|在|把|给|給|帮忙搜|傳|发|發|找)"#
    private static let english =
        #"^(?:please )?(?:(?:can|could|would|will) you (?:please )?)?(?:just |only )?"# +
        #"(?:(?:tell|show) me (?:how|where|what|which|when)|(?:guide|walk|talk) me through|teach me"# +
        #"|explain (?:how|where|what|which)|how (?:can|do|would|should|could) i|where (?:is|are|can i|do i))\b"#
    private static let noAction =
        #"^(?:(?:请|請)?(?:先)?(?:不要|请勿|請勿|别|別|不用|禁止|无需|無需|不要再)"# +
        #"(?:直接|替我|为我|為我|帮我|幫我|自行|实际|實際|亲自|親自|自己|进行|進行){0,2}"# +
        #"(?:做)?(?:任何)?(?:操作|动手|動手|执行|執行|点击|點擊|动鼠标|動滑鼠)(?:了|哦|啊)?"# +
        #"|(?:please )?(?:don't|do not|never) (?:act|operate|do (?:it|that) for me|do anything|perform any actions?"# +
        #"|take (?:any )?actions?|click(?: anything)?|interact)"# +
        #"|(?:guidance|instructions|explanation) only)$"#

    public static func matches(_ text: String) -> Bool {
        let raw = text.precomposedStringWithCompatibilityMapping.lowercased()
        let visible = unquoted(raw).replacingOccurrences(of: "’", with: "'")
        let words = visible.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if words.range(of: english, options: .regularExpression) != nil { return true }
        let compact = words.replacingOccurrences(of: " ", with: "")
        let zh = compact.replacingOccurrences(of: opening, with: "", options: .regularExpression)
        if zh.range(of: teaching, options: .regularExpression) != nil { return true }
        if zh.range(of: action, options: .regularExpression) == nil,
           zh.range(of: location, options: .regularExpression) != nil { return true }
        // A scope limit like "don't act on other windows" is not a blanket
        // request for instruction. Only a whole clause can forbid action.
        return visible.split(whereSeparator: { $0.isNewline || ",;.!?。！？".contains($0) }).contains { clause in
            let parts = clause.split(whereSeparator: \.isWhitespace)
            return parts.joined(separator: " ").range(of: noAction, options: .regularExpression) != nil ||
                parts.joined(separator: "").range(of: noAction, options: .regularExpression) != nil
        }
    }

    /// A mismatched opening quote shields the rest of the payload. A
    /// contraction or possessive apostrophe does not start a quote.
    private static func unquoted(_ text: String) -> String {
        let pairs: [Character: Character] = [
            "「": "」", "『": "』", "“": "”", "‘": "’", "\"": "\"", "'": "'", "\u{60}": "\u{60}"
        ]
        let chars = Array(text)
        var stack = [Character]()
        var escaped = false
        var result = ""
        for (i, ch) in chars.enumerated() {
            if escaped { escaped = false; continue }
            if !stack.isEmpty, ch == "\\" { escaped = true; continue }
            if ch == "'", i > 0, i + 1 < chars.count,
               chars[i - 1].isLetter || chars[i - 1].isNumber,
               chars[i + 1].isLetter || chars[i + 1].isNumber {
                if stack.isEmpty { result.append(ch) }
                continue
            }
            if stack.last == ch {
                stack.removeLast()
                if stack.isEmpty { result.append("…") }
            } else if let close = pairs[ch],
                      ch != "'" || i == 0 || !chars[i - 1].isASCII || !(chars[i - 1].isLetter || chars[i - 1].isNumber) {
                stack.append(close)
            } else if stack.isEmpty {
                result.append(ch)
            }
        }
        if !stack.isEmpty { result.append("…") }
        return result
    }
}
