import AppKit
import ApplicationServices
import FreefallCore

/// One direct request limited to the current board or canvas. Owned by the
/// serial input queue. No AX values, document names or paths leave this object.
final class CanvasPin {
    private let target: String
    private var captured: (AXNode, CanvasIdentity)?
    private var lost = false

    init?(_ task: TaskUpdated) {
        guard task.startedByUser, task.state == "active", task.revision_id == nil,
              let target = task.canvas_target, ["freeform", "photoshop"].contains(target) else { return nil }
        self.target = target
    }

    private func front() -> ProcessIdentity? {
        guard let app = Apps.frontmost else { return nil }
        let bundle = app.bundleIdentifier?.lowercased()
        let name = app.localizedName?.lowercased() ?? ""
        if target == "freeform" {
            guard bundle == "com.apple.freeform" || ["无边记", "無邊記", "freeform"].contains(name) else { return nil }
        } else {
            guard bundle == "com.adobe.photoshop" || name.hasPrefix("adobe photoshop") || name == "photoshop" else { return nil }
        }
        return ProcessIdentity.of(app.processIdentifier)
    }

    private func read(_ process: ProcessIdentity) -> (AXNode, CanvasIdentity)? {
        let root = AXNode.application(pid: process.pid)
        AXUIElementSetMessagingTimeout(root.element, 0.12)
        guard let win = root.node(kAXMainWindowAttribute) ?? root.node(kAXFocusedWindowAttribute)
            ?? root.focused?.node(kAXWindowAttribute) else { return nil }
        AXUIElementSetMessagingTimeout(win.element, 0.12)
        guard win.pid == process.pid, win.role == "AXWindow", !win.isSecure,
              win.attr(kAXModalAttribute) as? Bool != true else { return nil }
        return (win, CanvasIdentity(process: process, document: win.string(kAXDocumentAttribute), title: win.title))
    }

    func begin() {
        if let owner = front() { captured = read(owner) }
    }

    func permits(_ action: Command, mapping: Mapping?, element: AXNode? = nil) -> Bool {
        // Releases, questions and waits must always be able to finish.
        guard action.isMutating || action.verb == "move" else { return true }
        if lost { return false }
        if case .open = action { return captured == nil }
        guard check(action, mapping: mapping, element: element) else { lost = true; return false }
        return true
    }

    private func check(_ action: Command, mapping: Mapping?, element: AXNode?) -> Bool {
        guard let owner = front(), let current = read(owner) else { return false }
        if let (window, identity) = captured {
            guard identity.matches(current.1, sameWindow: CFEqual(window.element, current.0.element)) else { return false }
        }
        // The command box may have been in front at activation. Adopt any
        // stronger document identity that becomes available after autosave.
        captured = current
        let win = current.0
        if let element {
            guard element.pid == owner.pid else { return false }
            if let parent = element.node(kAXWindowAttribute), !CFEqual(parent.element, win.element) { return false }
        }
        if ["click", "double", "scroll"].contains(action.verb), let point = action.point, let mapping {
            let p = mapping.toGlobal(Double(point.x), Double(point.y))
            let hit = AXNode.application(pid: owner.pid).element(at: CGPoint(x: p.x, y: p.y))
            if let window = hit?.node(kAXWindowAttribute), window.subrole == "AXStandardWindow",
               !CFEqual(window.element, win.element) { return false }
        }
        if action.verb == "drag" {
            guard let frame = win.frame, let path = CanvasIdentity.path(action, mapping: mapping, inside: frame),
                  !path.isEmpty else { return false }
            for point in [path[0], path[path.count / 2], path[path.count - 1]] {
                guard Apps.pidAt(point, excluding: [ProcessInfo.processInfo.processIdentifier]) == owner.pid else { return false }
                if let hit = AXNode.application(pid: owner.pid).element(at: point),
                   let window = hit.node(kAXWindowAttribute), !CFEqual(window.element, win.element) { return false }
            }
        }
        return front() == owner
    }
}
