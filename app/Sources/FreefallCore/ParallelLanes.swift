import Foundation

/// The window title is local to the picker and confirmation card. The server
/// only gets a process/window key and the short application name.
public struct LaneWindowID: Equatable, Sendable, Identifiable {
    public let process: ProcessIdentity
    public let number: UInt32
    public let app: String
    public let title: String
    public var id: String { "\(process.pid)-\(number)-\(process.startSec)-\(process.startUsec)" }

    public init(process: ProcessIdentity, number: UInt32, app: String, title: String) {
        self.process = process
        self.number = number
        self.app = app
        self.title = title
    }
}

/// Every route, including a split spoken request, goes through an editable
/// allocation screen. Nothing here authorises a desktop action.
public enum LanePlan {
    public static let colours: [UInt32] = [0x245AD3, 0x047568, 0x8544B8]

    /// Preserve the whole request for editing when a split is ambiguous,
    /// dependent or too long. Never submit such a batch as an ordinary task.
    public static func allocation(_ request: String) -> [String]? {
        guard !ordered(request), let parts = clauses(request), parts.count > 1 else { return nil }
        return split(request) ?? [request, ""]
    }

    public static func split(_ request: String) -> [String]? {
        guard !ordered(request), let parts = clauses(request), (2...colours.count).contains(parts.count),
              parts.allSatisfy(validGoal) else { return nil }
        return parts
    }

    /// "先算总价，同时拟标题，再把两者写进 Word" is one ordered workflow: it
    /// opens with "first" and a later step follows the others, so "同时" there
    /// is not a request for independent windows. Quoted text never counts.
    public static func ordered(_ request: String) -> Bool {
        let text = request.replacingOccurrences(of: #"“[^”]*”|「[^」]*」|『[^』]*』|"[^"]*""#, with: "\u{FFFC}",
                                                options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let first = #"^(?:请|帮我|麻烦)?\s*(?:先|首先)|^(?:please\s+)?first\b"#
        let next = #"[，,；;。]\s*(?:再|然后|接着|随后|之后|最后)|(?:,|;)\s*(?:then|after that|finally)\b"#
        return text.range(of: first, options: [.regularExpression, .caseInsensitive]) != nil &&
            text.range(of: next, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Split only explicit parallel clauses, never quoted literal text.
    private static func clauses(_ request: String) -> [String]? {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.unicodeScalars.count <= 6000 else { return nil }
        let markers = #"(?:^|[，,；;。]\s*|\s+|(?=一边|一邊|同时|同時))(?:一边|一邊|同时|同時|并行[：:]?|並行[：:]?|与此同时|同一时间|while\b|meanwhile\b|at the same time\b|in parallel[:]?|simultaneously\b)\s*"#
        guard let regex = try? NSRegularExpression(pattern: markers, options: .caseInsensitive) else { return nil }
        var ranges: [NSRange] = []
        let pairs: [Character: Character] = ["“": "”", "「": "」", "『": "』", "\"": "\"", "‘": "’"]
        var close: Character?
        var start = 0
        var offset = 0
        for ch in text {
            offset += ch.utf16.count
            if ch == close {
                ranges.append(NSRange(location: start, length: offset - start))
                close = nil
            } else if close == nil, let end = pairs[ch] {
                start = offset - ch.utf16.count
                close = end
            }
        }
        guard close == nil else { return nil }
        var parts: [String] = []
        var cursor = text.startIndex
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard !ranges.contains(where: { NSIntersectionRange($0, match.range).length > 0 }),
                  let range = Range(match.range, in: text) else { continue }
            let clause = text[cursor..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if !clause.isEmpty { parts.append(clause) }
            cursor = range.upperBound
        }
        parts.append(String(text[cursor...]).trimmingCharacters(in: .whitespacesAndNewlines))
        return parts
    }

    public static func validGoal(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.unicodeScalars.count <= 1800, (clauses(t)?.count ?? 1) < 2,
              t.unicodeScalars.allSatisfy({ $0.properties.generalCategory != .format && ($0.properties.generalCategory != .control || $0 == "\n") })
        else { return false }
        let transfer = #"剪贴板|剪貼簿|跨窗|另一个窗口|另一個視窗|上一步|前一步|上个任务|上一项|刚才的结果|查到的|上述结果|上面的结果|\b(?:clipboard|previous (?:task|result|step)|other window|those results|other lane)\b"#
        return t.range(of: transfer, options: [.regularExpression, .caseInsensitive]) == nil
    }

    /// A process with more than one window isn't an eligible target. Recheck
    /// uniqueness here too so stale selection indices can never alias.
    public static func valid(windows: [LaneWindowID], goals: [String]) -> Bool {
        (2...colours.count).contains(windows.count) && goals.count == windows.count &&
        goals.allSatisfy(validGoal) && Set(goals.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }).count == goals.count &&
        windows.allSatisfy { $0.number != 0 && $0.process.pid > 0 } &&
        Set(windows.map(\.process.pid)).count == windows.count && Set(windows.map(\.number)).count == windows.count
    }
}

public struct LaneIdentity: Equatable, Sendable {
    public let id: String
    public let group: UUID
    public let window: LaneWindowID
    public let colour: UInt32
    public var hex: String { String(format: "#%06X", colour) }
    public var namespace: String { "l\(id)" }

    public init?(number: Int, group: UUID, window: LaneWindowID) {
        guard (1...LanePlan.colours.count).contains(number), window.number != 0, window.process.pid > 0,
              !window.app.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              window.app.unicodeScalars.count <= 80,
              window.app.unicodeScalars.allSatisfy({ scalar in
                  scalar == " " || ![.control, .format, .privateUse, .unassigned, .surrogate, .spaceSeparator,
                                     .lineSeparator, .paragraphSeparator].contains(scalar.properties.generalCategory)
              }) else { return nil }
        id = String(number)
        self.group = group
        self.window = window
        colour = LanePlan.colours[number - 1]
    }

    public var create: SessionCreate {
        var value = SessionCreate(displays: [], mode: .background, inputBackend: "ax", targetApp: window.app,
                                  capture: .app, capabilities: ["ax.elements"])
        value.platform = "macos"
        value.modes = ["background"]
        value.drive_consent = false
        value.app_notes = false
        value.confirmations = true
        value.lane_id = id
        value.lane_label = window.app
        value.lane_color = hex
        value.lane_group = group.uuidString.lowercased()
        value.lane_window = window.id
        return value
    }

    public static func state(paused: Bool) -> ClientState {
        var state = ClientState(held: [], frontmostApp: nil, pointerX: 0, pointerY: 0)
        state.lane_paused = paused
        return state
    }

    /// Ordinary sessions must reject lane-tagged events too. Otherwise an
    /// accidental route to a Drive session could give a lane access to HID.
    public static func tagged(_ data: JSONValue) -> Bool {
        data.object?.keys.contains(where: { $0.hasPrefix("lane_") }) == true || hasNestedTags(data)
    }

    private static func hasNestedTags(_ data: JSONValue) -> Bool {
        data["cmds"]?.array?.contains { item in
            item.object?.keys.contains { $0.hasPrefix("lane_") } == true
        } == true
    }

    public func accepts(_ event: Envelope, session: String?) -> Bool {
        guard let owner = event.session, !owner.isEmpty, let fields = event.data.object,
              !Self.hasNestedTags(event.data) else { return false }
        if event.type == EventType.sessionCreated {
            guard session == nil, owner == fields["session"]?.string else { return false }
        } else {
            guard owner == session else { return false }
        }
        let required = [EventType.sessionCreated, EventType.commands, EventType.confirmRequest, EventType.taskUpdated, EventType.inkDraw]
        guard required.contains(event.type) || Self.tagged(event.data) else { return true }
        guard fields["lane_id"]?.string == id,
              fields["lane_label"]?.string?.utf8.elementsEqual(window.app.utf8) == true,
              fields["lane_color"]?.string == hex else { return false }
        if let peer = fields["lane_window"], peer.string != window.id { return false }
        if let peer = fields["lane_group"], peer.string != group.uuidString.lowercased() { return false }
        return true
    }

    /// Filter before parsing, including the operation on a confirmation.
    /// Never pass unrecognised forms to coordinate, image or ink parsers.
    public static func parseCommand(_ line: String) -> Command? {
        guard line.utf8.count <= 12_000,
              let verb = line.split(maxSplits: 1, whereSeparator: \.isWhitespace).first.map(String.init),
              ["press", "type", "point", "wait", "done", "say", "note"].contains(verb),
              let action = CommandParser.parse(line)?.command, verb == action.verb else { return nil }
        return action
    }

    /// A strict allowlist checked independently of server safety policy.
    /// Neither a mode switch nor an approval can authorise a fallback.
    public func command(_ wire: WireCommand) -> Command? {
        guard wire.mode == "background", !wire.cmd_id.isEmpty, wire.target == nil, wire.image == nil,
              let c = Self.parseCommand(wire.line) else { return nil }
        switch c {
        case .pressElement, .typeElement, .pointElement:
            guard let ref = wire.element, ref.table.hasPrefix(namespace + "e"), ref.n == c.element,
                  wire.ax_only == true else { return nil }
            if case .typeElement(_, let text) = c {
                guard !text.isEmpty, text.unicodeScalars.allSatisfy({
                    $0.properties.generalCategory != .format && ($0.properties.generalCategory != .control || $0 == "\n")
                }) else { return nil }
            }
        case .wait, .done, .note, .say:
            guard wire.element == nil else { return nil }
        default: return nil
        }
        return c
    }
}

/// One group-wide cancellation flag and generation per lane. No lock is ever
/// held over an AX call. A cancellation invalidates every outstanding ticket
/// before the first socket is notified, even when one application is hung.
public final class LaneGate: @unchecked Sendable {
    public struct Ticket: Equatable, Sendable {
        fileprivate let lane: String
        fileprivate let generation: UUID
    }
    private let lock = NSLock()
    private var cancelled = false
    private var running: [String: UUID] = [:]
    private var paused = Set<String>()

    public init(ids: [String]) {
        for id in ids { running[id] = UUID() }
    }
    public func ticket(_ id: String) -> Ticket? {
        lock.withLock {
            guard !cancelled, let epoch = running[id] else { return nil }
            return Ticket(lane: id, generation: epoch)
        }
    }
    public func accepts(_ ticket: Ticket) -> Bool {
        lock.withLock { !cancelled && running[ticket.lane] == ticket.generation }
    }
    @discardableResult public func pause(_ id: String) -> Bool {
        lock.withLock {
            guard !cancelled, running.removeValue(forKey: id) != nil else { return false }
            paused.insert(id)
            return true
        }
    }
    @discardableResult public func resume(_ id: String) -> Bool {
        lock.withLock {
            guard !cancelled, paused.remove(id) != nil else { return false }
            running[id] = UUID()
            return true
        }
    }
    public func stop(_ id: String) {
        lock.withLock {
            running.removeValue(forKey: id)
            _ = paused.remove(id)
        }
    }
    public func stopAll() {
        lock.withLock { cancelled = true }
    }
}
