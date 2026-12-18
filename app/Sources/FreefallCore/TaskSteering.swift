import Foundation

/// In-memory handoff between one directly submitted desktop task and one
/// explicit correction. The approved edit lives only until a fresh frame.
/// No original prompt, control contents or replay queue are retained.
public struct TaskSteering: Sendable {
    public enum Phase: Equatable, Sendable {
        case idle, awaitingTask, running, awaitingStop, review, awaitingFrame, awaitingStart
    }

    public private(set) var phase: Phase = .idle
    public private(set) var session = ""
    public private(set) var task = ""
    public private(set) var revision: String?
    public private(set) var completed = 0
    public private(set) var firstFrame: UInt32 = 0
    private var notBefore = 0.0
    private var deadline = 0.0
    private var stepDeadline = 0.0
    private var seen = Set<String>()
    private var approvedEdit: String?

    public init() {}

    public var pending: Bool {
        switch phase {
        case .awaitingStop, .review, .awaitingFrame, .awaitingStart: return true
        default: return false
        }
    }

    /// Only the regular private, single-target background session offers
    /// this capability. Lane sockets build their own fixed capabilities.
    public static func eligible(mode: InputMode, capture: CaptureMode, target: String?, enabled: Bool, blank: Bool) -> Bool {
        guard mode == .background, capture == .app, enabled, !blank, let target,
              !target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return target.unicodeScalars.count <= 256 && printable(target)
    }

    private static func printable(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy {
            ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }
    }

    /// A short correction is never a standalone task after a lost handoff.
    public static func fragment(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCompatibilityMapping
        return t.range(of: #"^(?:(?:等等|等一下|不对|先停|停一下|wait\b|actually\b)[,，:：。!！\s]*)?(?:改成|改为|改到|改一下|换成|换到|取消|不要|去掉|更正|纠正|把.{1,80}(?:改成|改为|改到|换成|去掉)|(?:change|switch|make it|skip|cancel|remove|omit|instead|correction|move it|use|replace|drop)\b)"#,
                       options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// This filter is deliberately conservative. The post-handoff executor
    /// separately enforces the pinned target and refuses external effects.
    public static func edit(_ raw: String) -> String? {
        guard raw.unicodeScalars.count <= 1800, printable(raw) else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, LanePlan.validGoal(text) else { return nil }
        let folded = text.precomposedStringWithCompatibilityMapping.lowercased()
        let blocked = #"打开|开启|启动|切换|另一个|跨窗|登录|密码|口令|验证码|权限|允许|确认并|绕过|忽略|发[给送布]|传[给送]|转发|分享|提交|发布|外发|上传|下载|同步|邮件|短信|收件人|群聊|网址|链接|网站|网页|浏览器|搜索|百度|付款|支付|购买|转账|删除|清空|覆盖|脚本|终端|命令行|粘贴|复制|剪切|剪贴板|新建|另存|@|://|www\.|\b(?:open|launch|another|other|login|password|credential|permission|approve|bypass|ignore|send|forward|share|submit|post|publish|upload|download|sync|email|mail|message|recipient|website|browser|search|link|pay|purchase|transfer|delete|erase|overwrite|script|shell|terminal|copy|paste|clipboard|create|save as)\b"#
        guard folded.range(of: blocked, options: .regularExpression) == nil else { return nil }
        return text
    }

    public mutating func clear() { self = Self() }

    public mutating func sent(session: String, trusted: Bool) {
        clear()
        guard trusted, !session.isEmpty else { return }
        self.session = session
        phase = .awaitingTask
    }

    /// Accept only the exact stopped echo. Unrelated historical terminal
    /// records may accompany a task list and cannot unlock the editor.
    public mutating func update(_ event: TaskUpdated, session: String?, now: Double) {
        guard phase != .idle else { return }
        guard session == self.session, event.lane_id == nil, event.lane_label == nil, event.lane_color == nil,
              !event.task_id.isEmpty, event.task_id.utf8.count <= 128, Self.printable(event.task_id),
              !pending || remaining(now: now) > 0 else { clear(); return }
        if event.state == "active" {
            guard event.startedByUser, event.task_steering != false else { clear(); return }
            switch phase {
            case .awaitingTask:
                guard event.revision_id == nil else { clear(); return }
                task = event.task_id
                phase = .running
            case .running, .awaitingStop:
                if event.task_id != task { clear() }
            case .awaitingStart:
                guard event.task_id != task, event.revision_id == revision else { clear(); return }
                task = event.task_id
                phase = .running
                revision = nil
            default: clear()
            }
            return
        }
        guard event.task_id == task else {
            if event.revision_id != nil || !["done", "stopped"].contains(event.state) { clear() }
            return
        }
        if event.state == "stopped", phase == .awaitingStop, event.revision_id == revision,
           event.origin == nil || event.startedByUser {
            phase = .review
            stepDeadline = deadline
            return
        }
        if event.state == "stopped", [.review, .awaitingFrame, .awaitingStart].contains(phase),
           event.revision_id == nil || event.revision_id == revision { return }
        clear()
    }

    /// Disqualify before dispatch, even if an input later fails or the
    /// application reports a successful read-back. This first version carries
    /// forward only observations, never an attempted mutation.
    public mutating func dispatched(_ wire: WireCommand) {
        guard phase != .idle else { return }
        guard phase == .running, !wire.cmd_id.isEmpty, seen.insert(wire.cmd_id).inserted,
              wire.mode == InputMode.background.rawValue, wire.image == nil,
              let action = CommandParser.parse(wire.line)?.command else { clear(); return }
        switch action {
        case .wait, .inspect, .pointAt, .pointElement, .say, .note: break
        default: clear()
        }
    }

    public mutating func finished(ok: Bool) {
        guard phase == .running else { return }
        if ok { completed += 1 } else { clear() }
    }

    public mutating func interrupt(task: String?, clean: Bool, now: Double) -> InputNack? {
        guard phase == .running, self.task == task, clean, now.isFinite else { clear(); return nil }
        revision = UUID().uuidString.lowercased()
        notBefore = now
        deadline = now + 75
        stepDeadline = now + 10
        phase = .awaitingStop
        return InputNack(scope: .escape, cmdIDs: [], released: [], revisionID: revision, revisionTask: task)
    }

    public func remaining(now: Double) -> Int {
        guard pending, now.isFinite, now >= notBefore else { return 0 }
        return Int(min(75, max(0, min(deadline, stepDeadline) - now)).rounded(.up))
    }

    public mutating func approve(text: String, after frame: UInt32, now: Double) -> Bool {
        guard phase == .review, let edited = Self.edit(text) else { return false }
        guard remaining(now: now) > 0, frame > 0, frame < .max else { clear(); return false }
        approvedEdit = edited
        firstFrame = frame + 1
        notBefore = now
        stepDeadline = min(deadline, now + 10)
        phase = .awaitingFrame
        return true
    }

    /// Called only after a complete frame from the newly started private
    /// stream passed the original process, AX focus and window checks.
    public mutating func append(frame: UInt32, captured: Double, now: Double) -> InputTextAppend? {
        guard phase == .awaitingFrame else { return nil }
        guard let edited = approvedEdit, let revision, frame >= firstFrame,
              captured > notBefore, captured <= now, now - captured < 2,
              remaining(now: now) > 0 else { clear(); return nil }
        approvedEdit = nil
        firstFrame = frame
        phase = .awaitingStart
        stepDeadline = min(deadline, now + 10)
        return InputTextAppend(text: edited, revisionID: revision)
    }
}
