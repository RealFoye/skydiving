import AppKit
import ApplicationServices
import FreefallCore

/// A window selected locally, before any lane socket is opened. A reference
/// to the original AX window is retained even if the application replaces it
/// with an identically titled window at the same position.
public struct LaneWindow: Identifiable {
    public let identity: LaneWindowID
    public var id: String { identity.id }
    let root: AXNode
    let window: AXNode

    private struct Surface {
        let number: UInt32
        let frame: CGRect

        func matches(_ rect: CGRect) -> Bool {
            abs(rect.minX - frame.minX) <= 2 && abs(rect.minY - frame.minY) <= 2 &&
            abs(rect.width - frame.width) <= 2 && abs(rect.height - frame.height) <= 2
        }
    }

    /// Metadata only. Never start ScreenCaptureKit, enumerate controls in
    /// other applications or request a TCC permission to populate the picker.
    private static func surfaces() -> [pid_t: [Surface]] {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                   kCGNullWindowID) as? [[String: Any]] else { return [:] }
        var result: [pid_t: [Surface]] = [:]
        for row in rows {
            guard let owner = (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  owner != ProcessInfo.processInfo.processIdentifier,
                  (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let number = (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value, number != 0,
                  let b = row[kCGWindowBounds as String] as? [String: CGFloat],
                  let x = b["X"], let y = b["Y"], let w = b["Width"], let h = b["Height"],
                  x.isFinite, y.isFinite, (1...65535).contains(w), (1...65535).contains(h) else { continue }
            result[owner, default: []].append(Surface(number: number, frame: CGRect(x: x, y: y, width: w, height: h)))
        }
        return result
    }

    public static func discover(only target: ProcessIdentity? = nil) -> [LaneWindow] {
        guard AXPermission.trusted else { return [] }
        let visible = surfaces()
        var result: [LaneWindow] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            let pid = app.processIdentifier
            if let target, pid != target.pid || ProcessIdentity.of(pid) != target { continue }
            guard let matches = visible[pid], matches.count == 1, let surface = matches.first,
                  let name = app.localizedName, let process = ProcessIdentity.of(pid) else { continue }
            let root = AXNode.application(pid: pid)
            AXUIElementSetMessagingTimeout(root.element, 0.15)
            let windows = root.windows
            guard windows.count == 1, let window = windows.first, let frame = window.frame,
                  surface.matches(frame), window.pid == pid, window.role == "AXWindow",
                  window.subrole == "AXStandardWindow", !window.isSecure else { continue }
            let identity = LaneWindowID(process: process, number: surface.number, app: name, title: window.title)
            guard LaneIdentity(number: 1, group: UUID(), window: identity) != nil else { continue }
            result.append(LaneWindow(identity: identity, root: root, window: window))
        }
        return result.sorted { $0.identity.app.localizedCaseInsensitiveCompare($1.identity.app) == .orderedAscending }
    }

    /// Fail closed on another window, a new process, title drift, a sheet,
    /// a recycled CGWindowID or a mismatch between AX and WindowServer.
    func bounds() -> CGRect? {
        let process = identity.process
        guard ProcessIdentity.of(process.pid) == process,
              let surfaces = Self.surfaces()[process.pid], surfaces.count == 1, let surface = surfaces.first,
              surface.number == identity.number else { return nil }
        let windows = root.windows
        guard windows.count == 1, let current = windows.first, CFEqual(current.element, window.element),
              window.pid == process.pid, window.role == "AXWindow", window.subrole == "AXStandardWindow",
              window.title == identity.title, !window.isSecure,
              window.attr(kAXMinimizedAttribute) as? Bool != true,
              window.attr(kAXModalAttribute) as? Bool != true, let rect = window.frame,
              surface.matches(rect), rect.width >= 2, rect.height >= 2,
              !window.children.contains(where: { $0.role == "AXSheet" || $0.role == "AXDialog" }) else { return nil }
        if let focused = root.node(kAXFocusedWindowAttribute), !CFEqual(focused.element, window.element) { return nil }
        return rect
    }

    private func inWindow(_ node: AXNode) -> Bool {
        guard node.pid == identity.process.pid, let owner = node.node(kAXWindowAttribute) else { return false }
        return CFEqual(window.element, owner.element)
    }

    /// Never read or report AXValue, including from static text or an
    /// unnamed editor. Stop before traversing secure controls and dialogs.
    private static func safe(_ node: AXNode) -> Bool {
        let role = node.role, subrole = node.subrole
        guard !role.isEmpty, !AXSearch.isSecure(role: role, subrole: subrole),
              !["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton", "AXToolbarButton"].contains(subrole),
              !ElementContext.isDialog(role: role, subrole: subrole, title: ""),
              node.attr("AXProtectedContent") as? Bool != true else { return false }
        return true
    }

    private static func fields(_ node: AXNode) -> [String] {
        [node.title, node.label, node.string("AXPlaceholderValue") ?? "", node.identifier, node.string(kAXHelpAttribute) ?? ""]
    }

    private static func displayName(_ fields: [String]) -> String {
        fields.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
    }

    private func entry(_ node: AXNode, in rect: CGRect) -> ElementEntry<AXNode>? {
        let role = node.role
        guard AXSearch.roles.contains(role), inWindow(node), Self.safe(node),
              let frame = node.frame, frame.width > 1, frame.height > 1, rect.contains(frame) else { return nil }
        let fields = Self.fields(node)
        guard LaneControlPolicy.allowed(fields: fields), !Self.displayName(fields).isEmpty else { return nil }
        let enabled = node.attr(kAXEnabledAttribute) as? Bool == true
        let snapshot = ElementSnapshot(role: role, name: fields.joined(separator: "\u{1F}"),
                                       frame: [Double(frame.minX), Double(frame.minY), Double(frame.width), Double(frame.height)],
                                       enabled: enabled, pid: node.pid)
        let info = AXElementInfo(role: role, title: fields[0].nilIfEmpty, label: fields[1].nilIfEmpty,
                                 placeholder: fields[2].nilIfEmpty, id: fields[3].nilIfEmpty,
                                 x: Int(frame.minX - rect.minX), y: Int(frame.minY - rect.minY),
                                 w: Int(frame.width), h: Int(frame.height), help: fields[4].nilIfEmpty)
        return ElementEntry(info: info, actionable: LaneControlPolicy.actionable(role), snapshot: snapshot, ref: node)
    }

    struct Read {
        let frame: CGRect
        let entries: [ElementEntry<AXNode>]
        let truncated: Bool
    }

    func read(continueReading: () -> Bool) -> Read? {
        guard continueReading(), let frame = bounds() else { return nil }
        var stack = Array(window.children.reversed())
        var seen = 0
        var found: [ElementEntry<AXNode>] = []
        while !stack.isEmpty, seen < 2500, found.count < 450 {
            guard continueReading() else { return nil }
            let node = stack.removeLast()
            seen += 1
            guard node.pid == identity.process.pid, Self.safe(node) else { continue }
            if let item = entry(node, in: frame) { found.append(item) }
            if !node.isText && node.role != "AXWindow" {
                stack.append(contentsOf: node.children.reversed())
            }
        }
        guard continueReading(), bounds() == frame else { return nil }
        let (entries, cut) = ElementOrdering.numbered(found)
        return Read(frame: frame, entries: entries, truncated: cut || !stack.isEmpty)
    }

    struct Check {
        let context: ConfirmContext
        let focus: AXNode?
        let label: String
        let center: CGPoint

        func sameFocus(as check: Check) -> Bool {
            switch (focus, check.focus) {
            case (nil, nil): return true
            case (let a?, let b?): return CFEqual(a.element, b.element)
            default: return false
            }
        }
    }

    /// A child can be moved into a different window or protected subtree
    /// without its own AX reference changing. Recheck the parent chain too.
    func check(_ expected: ElementEntry<AXNode>, action: Command) -> Check? {
        guard let frame = bounds(), let current = entry(expected.ref, in: frame),
              expected.snapshot.enabled == current.snapshot.enabled,
              ElementCheck.changed(expected.snapshot, current.snapshot) == nil,
              let point = current.snapshot.center else { return nil }
        let node = current.ref
        var ancestor = node.parent
        for _ in 0..<40 {
            guard let p = ancestor, p.pid == identity.process.pid, Self.safe(p),
                  LaneControlPolicy.allowed(fields: Self.fields(p)) else { return nil }
            if CFEqual(p.element, window.element) { break }
            ancestor = p.parent
        }
        guard let owner = ancestor, CFEqual(owner.element, window.element) else { return nil }
        let focus = root.focused
        if let focus, !(CFEqual(focus.element, window.element) || inWindow(focus)) || !Self.safe(focus) { return nil }
        let fields = Self.fields(node)
        guard LaneControlPolicy.allowed(fields: fields),
              current.snapshot.name == fields.joined(separator: "\u{1F}") else { return nil }
        switch action {
        case .pressElement:
            guard current.snapshot.enabled, LaneControlPolicy.pressable.contains(current.info.role),
                  node.actions.contains(kAXPressAction) else { return nil }
        case .typeElement:
            // AXValue replaces the entire field, so never use it unless the
            // field reports it is empty. No clicks, focus or keyboard fallback.
            guard current.snapshot.enabled, LaneControlPolicy.editable.contains(current.info.role),
                  node.isSettable(kAXValueAttribute), node.characterCount == 0 else { return nil }
        case .pointElement: break
        default: return nil
        }
        guard let front = Apps.frontmost?.processIdentifier else { return nil }
        let context = ConfirmContext(frontmostApp: String(front), focusRole: focus?.role,
                                     focusTitle: focus.map { Self.displayName(Self.fields($0)) },
                                     focusContext: "\(id)|\(identity.title)|\(current.snapshot.name)")
        return Check(context: context, focus: focus, label: Self.displayName(fields),
                     center: CGPoint(x: point.x, y: point.y))
    }
}

extension AXNode {
    var characterCount: Int? { (attr(kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue }
}
