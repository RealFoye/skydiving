import AppKit
import ApplicationServices
import FreefallCore

/// Only local references are kept. The app name and window title are for
/// review, never additional fields on a wire request.
struct SteeringReading {
    let entries: [ElementEntry<AXNode>]
    let elements: [AXElementInfo]
    let focused: Int?
    let truncated: Bool
}

struct SteeringWindow {
    let identity: LaneWindowID
    let matches: () -> Bool
    let read: (Mapping) -> SteeringReading?
    let write: (Executor, String, () -> Bool) -> ExecOutcome

    static func pin(target: String, process: ProcessIdentity) -> SteeringWindow? {
        let query = target.lowercased()
        func sameApp() -> Bool {
            let matches = NSWorkspace.shared.runningApplications.filter {
                $0.bundleIdentifier?.lowercased() == query || $0.localizedName?.lowercased() == query ||
                    $0.executableURL?.lastPathComponent.lowercased() == query
            }
            guard matches.count == 1, matches.first?.processIdentifier == process.pid,
                  let front = Apps.frontmost?.processIdentifier else { return false }
            // Typing in our own review panel may activate Skydiving. The
            // original app's AX focused window and control must not change.
            return front == process.pid || front == ProcessInfo.processInfo.processIdentifier
        }
        guard sameApp(), let window = LaneWindow.discover(only: process).first,
              let focus = window.root.focused else { return nil }
        let role = focus.role
        guard let original = ElementReader.snapshot(focus) else { return nil }
        func matches() -> Bool {
            guard sameApp(), window.bounds() != nil,
                  let focusedWindow = window.root.node(kAXFocusedWindowAttribute),
                  CFEqual(focusedWindow.element, window.window.element),
                  let current = window.root.focused, current.pid == process.pid,
                  current.role == role, !role.isEmpty, CFEqual(current.element, focus.element),
                  ElementCheck.changed(original, ElementReader.snapshot(current)) == nil,
                  !current.isSecure, current.attr("AXProtectedContent") as? Bool != true,
                  LaneControlPolicy.allowed(fields: [current.title, current.label, current.identifier,
                                                    current.string("AXPlaceholderValue") ?? ""]) else { return false }
            if CFEqual(current.element, window.window.element) { return true }
            guard let owner = current.node(kAXWindowAttribute) else { return false }
            return CFEqual(owner.element, window.window.element)
        }
        guard matches() else { return nil }
        func read(_ mapping: Mapping) -> SteeringReading? {
            // Reuse the value-free, single-window lane reader. Convert
            // Quartz points to pixels of this captured frame. An empty text
            // editor may have no label and is still the exact pinned focus.
            guard matches(), let table = window.read(continueReading: { true }) else { return nil }
            var candidates = table.entries
            if !candidates.contains(where: { CFEqual($0.ref.element, focus.element) }),
               ["AXTextArea", "AXTextField"].contains(role), let rect = focus.frame, table.frame.contains(rect) {
                let info = AXElementInfo(role: role, title: focus.title.nilIfEmpty, label: focus.label.nilIfEmpty,
                                         x: 0, y: 0, w: 1, h: 1)
                candidates.append(ElementEntry(info: info, actionable: true, snapshot: original, ref: focus))
            }
            let visible = candidates.compactMap { entry -> ElementEntry<AXNode>? in
                guard let rect = entry.ref.frame, let snapshot = ElementReader.snapshot(entry.ref),
                      snapshot.pid == process.pid, !entry.ref.isSecure,
                      let start = mapping.toShot(rect.minX, rect.minY),
                      let end = mapping.toShot(min(rect.maxX, mapping.display.x + mapping.display.widthPt - 0.5),
                                               min(rect.maxY, mapping.display.y + mapping.display.heightPt - 0.5)),
                      end.x > start.x, end.y > start.y else { return nil }
                var item = entry
                item.snapshot = snapshot
                item.info.value = nil
                item.info.x = start.x
                item.info.y = start.y
                item.info.w = end.x - start.x
                item.info.h = end.y - start.y
                return item
            }
            let (entries, cut) = ElementOrdering.numbered(visible)
            let matchesFocus = entries.filter { CFEqual($0.ref.element, focus.element) && $0.snapshot.enabled }
            let number = matchesFocus.count == 1 && ["AXTextArea", "AXTextField"].contains(role)
                ? matchesFocus.first?.info.n : nil
            guard !entries.isEmpty, matches() else { return nil }
            return SteeringReading(entries: entries, elements: entries.map(\.info), focused: number, truncated: table.truncated || cut)
        }
        return SteeringWindow(identity: window.identity, matches: matches, read: read) { executor, text, permitted in
            // Never use the normal typing fallback here. It can post keys to
            // the process or use a different, previously focused AX field.
            guard executor.mode == .background, executor.targetApp == target,
                  executor.held.isEmpty, permitted(), matches(),
                  ["AXTextField", "AXTextArea"].contains(role), focus.isText, !focus.isSecure,
                  focus.attr(kAXEnabledAttribute) as? Bool == true, permitted() else {
                return ExecOutcome(ok: false, error: "stale_target", via: "none")
            }
            return verifiedWrite(executor, field: Executor.AXTextField(focus), text: text) {
                matches() && !focus.isSecure && permitted()
            }
        }
    }

    static func verifiedWrite(_ executor: Executor, field: Executor.AXTextField, text: String,
                              permitted: () -> Bool) -> ExecOutcome {
        guard !text.isEmpty, !field.isSecure, permitted(), let before = field.readValue(), before.utf16.count <= 100_000 else {
            return ExecOutcome(ok: false, error: "stale_target", via: "none")
        }
        let key: String
        var expected = text
        let range = field.readRange()
        if before.isEmpty && field.isSettable(kAXValueAttribute) {
            key = kAXValueAttribute
        } else {
            guard let range, range.length == 0, let insertion = Range(range, in: before),
                  field.isSettable(kAXSelectedTextAttribute) else {
                return ExecOutcome(ok: false, error: "stale_target", via: "none")
            }
            key = kAXSelectedTextAttribute
            expected = before.replacingCharacters(in: insertion, with: text)
        }
        // No event fallback, replacement of a selection, second write
        // or outgoing AXValue. Proof is checked on this Mac only.
        let started = executor.clock.now()
        guard field.readValue() == before, field.readRange() == range,
              permitted(), field.set(key, text),
              executor.waitForAXValue(field, matching: {
                  Executor.normalizeAXText($0) == Executor.normalizeAXText(expected)
              }) != nil, permitted() else { return Executor.uncertainAction }
        return ExecOutcome(ok: true, via: key == kAXValueAttribute ? "ax-value" : "ax-insert", postedAt: started)
    }
}
