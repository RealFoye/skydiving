import Foundation

/// Narrower than the ordinary AX executor. No links, menus, window/app
/// controls, keyboard shortcuts, unlabelled controls or pasteboard commands.
public enum LaneControlPolicy {
    public static let pressable: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXDisclosureTriangle", "AXTab"]
    public static let editable: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField"]
    public static func actionable(_ role: String) -> Bool { pressable.contains(role) || editable.contains(role) }

    public static func allowed(fields: [String]) -> Bool {
        let forbidden = #"密码|密碼|口令|验证码|驗證碼|动态码|動態碼|一次性代码|复制|複製|剪切|剪下|剪贴板|剪貼簿|粘贴|贴上|貼上|粘貼|打开应用|開啟應用|打开程序|開啟程式|切换应用|切換應用|切换窗口|切換視窗|在其他应用|在其他應用|password|passwd|passcode|one[- _]?time[- _]?(?:password|code)|securetext|credential|clipboard|pasteboard|\b(?:copy|cut|paste|launch|open in|open app|open application|switch (?:app|window|to)|otp|pin|cvv|cvc)\b"#
        guard !fields.isEmpty, fields.allSatisfy({ field in
            field.unicodeScalars.count <= 160 && field.unicodeScalars.allSatisfy {
                ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
            }
        }) else { return false }
        let text = fields.joined(separator: " ").precomposedStringWithCompatibilityMapping
            .replacingOccurrences(of: #"([a-z])([A-Z])"#, with: "$1 $2", options: .regularExpression)
            .replacingOccurrences(of: "_", with: " ")
        return text.range(of: forbidden, options: [.regularExpression, .caseInsensitive]) == nil
    }
}

/// Records the first frame carrying the current AX table. A later frame
/// marked unchanged can safely name the same table, but an old table or
/// future frame can never authorise an action.
public struct LaneTableSequence: Sendable {
    public private(set) var seq: UInt32 = 0
    public private(set) var table: String?
    private var first: UInt32 = 0
    public init() {}

    public mutating func publish(table id: String, size: [Int], entries: [AXElementInfo], truncated: Bool) -> AXElements? {
        guard seq < UInt32.max, !id.isEmpty, size.count == 2, size.allSatisfy({ (1...65535).contains($0) }),
              !entries.isEmpty, entries.count <= ElementOrdering.defaultLimit else { return nil }
        for (index, e) in entries.enumerated() {
            guard e.n == index + 1, e.value == nil, e.x >= 0, e.y >= 0, e.w > 0, e.h > 0,
                  e.w <= size[0] - e.x, e.h <= size[1] - e.y else { return nil }
        }
        seq += 1
        if table == id {
            return AXElements(table: id, frameSeq: seq, frame: size, elements: nil, unchanged: true)
        }
        first = seq
        table = id
        return AXElements(table: id, frameSeq: seq, frame: size, elements: entries, truncated: truncated ? true : nil)
    }

    public func accepts(_ wire: WireCommand) -> Bool {
        guard let frame = wire.frame_seq, frame > 0, frame <= seq else { return false }
        guard let ref = wire.element else { return true }
        return table == ref.table && frame >= first
    }
}
