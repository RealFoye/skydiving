import Foundation
import FreefallCore

/// Fixed categories only. No executable paths, arbitrary product names or
/// document titles are added to history or to a copied summary.
enum ReceiptApp: String {
    case finder, quickLook, calculator, preview, notes, freeform, photoshop
    case safari, chrome, edge, firefox, word, textEdit, pages

    static func known(_ id: String?) -> Self? {
        switch id?.lowercased() {
        case "com.apple.finder": return .finder
        case "com.apple.quicklook.quicklookuiservice": return .quickLook
        case "com.apple.calculator": return .calculator
        case "com.apple.preview": return .preview
        case "com.apple.notes": return .notes
        case "com.apple.freeform": return .freeform
        case "com.adobe.photoshop": return .photoshop
        case "com.apple.safari": return .safari
        case "com.google.chrome": return .chrome
        case "com.microsoft.edgemac": return .edge
        case "org.mozilla.firefox": return .firefox
        case "com.microsoft.word": return .word
        case "com.apple.textedit": return .textEdit
        case "com.apple.iwork.pages": return .pages
        default: return nil
        }
    }

    var label: String {
        switch self {
        case .finder: return tr("访达", "Finder")
        case .quickLook: return tr("快速查看", "Quick Look")
        case .calculator: return tr("计算器", "Calculator")
        case .preview: return tr("预览", "Preview")
        case .notes: return tr("备忘录", "Notes")
        case .freeform: return tr("无边记", "Freeform")
        case .photoshop: return "Photoshop"
        case .safari: return "Safari"
        case .chrome: return "Chrome"
        case .edge: return "Edge"
        case .firefox: return "Firefox"
        case .word: return "Word"
        case .textEdit: return tr("文本编辑", "TextEdit")
        case .pages: return "Pages"
        }
    }
}

extension Step {
    var receiptStamp: String {
        var parts = [String]()
        if let ms = elapsedMs, ms >= 0 { parts.append(String(format: tr("+%.1f 秒", "+%.1f s"), Double(ms) / 1000)) }
        if let code = frontAppCode, let app = ReceiptApp(rawValue: code) { parts.append(app.label) }
        return parts.joined(separator: " · ")
    }

    /// Derive the label from a closed list even when loading older records.
    var summaryAction: String {
        switch line.split(whereSeparator: { $0.isWhitespace }).first {
        case "type": return tr("输入", "Type")
        case "drag": return tr("拖动或绘制", "Drag or draw")
        case "move": return tr("移动", "Move")
        case "click", "double": return tr("点击", "Click")
        case "press", "hold", "release": return tr("按键或控件", "Key or control")
        case "scroll": return tr("滚动", "Scroll")
        case "wait": return tr("等待", "Wait")
        case "open": return tr("打开", "Open")
        case "focus": return tr("聚焦", "Focus")
        case "inspect": return tr("观察", "Inspect")
        case "point", "draw": return tr("指引", "Guide")
        case "done": return tr("结束", "Finish")
        default: return tr("其他", "Other")
        }
    }
}

extension TaskRecord {
    var receiptSummary: String {
        let outcome: String
        if userStopped { outcome = tr("用户接管或停止", "Stopped by user") }
        else if state == "stopped" { outcome = tr("已停止", "Stopped") }
        else if state == "done" { outcome = tr("已结束", "Finished") }
        else { outcome = tr("未结束", "Unfinished") }
        let modeNote = guidanceOnly == true ? tr("仅指引 · ", "Instructions only · ") : isRehearsal ? tr("演练 · ", "Preview · ") : ""
        var lines = [modeNote + outcome + " · " + tr("\(steps.count) 条回执", "\(steps.count) receipts")]
        if let reason = sessionEnd { lines.append(reason.note) }
        if let receipt = localFileReceipt {
            lines.append(receipt ? tr("已核对本地文件", "Local file verified") : tr("未确认文件保存", "Save unverified"))
        }
        if let waited = questionWaitMs, waited.isFinite, waited > 0 {
            lines.append(String(format: tr("等待回答 %.1f 秒", "Waited %.1f s for a reply"), waited / 1000))
        }
        for (n, step) in steps.enumerated() {
            let status = step.ok ? tr("收到回执", "Acknowledged") : step.failureText
            var parts = ["\(n + 1).", step.receiptStamp, step.summaryAction, status]
            if let wait = step.waitedMs, wait.isFinite, wait > 0 {
                parts.append(String(format: tr("等待确认 %.1f 秒", "Approval wait %.1f s"), wait / 1000))
            }
            lines.append(parts.filter { !$0.isEmpty }.joined(separator: "  "))
        }
        return lines.joined(separator: "\n")
    }
}
