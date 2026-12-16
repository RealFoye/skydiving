import CoreGraphics
import Foundation

/// Where the command box (the popover with the ask field) opens.
///
/// On a MacBook with a camera notch and a full menu bar, macOS can put the
/// Freefall icon behind the notch or drop it, and then the popover has
/// nothing to hang from. The command box then opens as a floating window
/// instead. It also opens from the global shortcut and when Freefall is
/// opened again from the Dock, Finder or Spotlight.
public enum CommandBox {
    public enum Presentation: Equatable, Sendable { case popover, floating }

    /// The popover only when the icon's button is drawn, visible, on its
    /// screen and clear of the notch; the floating window otherwise.
    /// All rects in screen coordinates.
    public static func presentation(button: CGRect?, visible: Bool, screen: CGRect?, notch: CGRect?) -> Presentation {
        guard visible, let b = button, b.width > 0, b.height > 0, let s = screen,
              s.contains(CGPoint(x: b.midX, y: b.midY)) else { return .floating }
        if let n = notch, n.intersects(b) { return .floating }
        return .popover
    }

    /// The notch: the strip at the top between the two areas beside it
    /// (`NSScreen.auxiliaryTopLeftArea` and `auxiliaryTopRightArea`); nil on
    /// a screen without one.
    public static func notch(leftArea: CGRect?, rightArea: CGRect?) -> CGRect? {
        guard let l = leftArea, let r = rightArea, !l.isEmpty, !r.isEmpty, r.minX > l.maxX else { return nil }
        return CGRect(x: l.maxX, y: min(l.minY, r.minY), width: r.minX - l.maxX, height: max(l.height, r.height))
    }

    /// Why the open shortcut cannot work on this Mac, in plain words; nil
    /// when it can. `systemHeld`: macOS itself acts on it (an input-source
    /// shortcut, `SystemShortcuts.holds`). `registered`: false when another
    /// app already holds it. Checked every time the shortcuts are registered.
    public static func openShortcutProblem(open: Shortcut?, talk: Shortcut, stop: Shortcut?,
                                           systemHeld: Bool, registered: Bool = true) -> String? {
        guard let open else { return nil }
        let fix = tr("请在设置的快捷键中修改“打开输入框”。", "Pick another in Settings > Shortcuts > Open the command box.")
        if open == talk { return tr("\(open.display) 已用于说话。\(fix)", "\(open.display) is your talk shortcut, so it cannot also open the command box. \(fix)") }
        if open == stop { return tr("\(open.display) 已用于停止。\(fix)", "\(open.display) is your stop shortcut, so it cannot also open the command box. \(fix)") }
        if systemHeld { return tr("\(open.display) 已用于切换输入法。\(fix)", "\(open.display) switches the keyboard input source on this Mac. \(fix)") }
        if !registered { return tr("\(open.display) 已被其他应用占用。\(fix)", "\(open.display) is already used by another app. \(fix)") }
        return nil
    }

    public static func barOrigin(size: CGSize, visibleFrame v: CGRect) -> CGPoint {
        CGPoint(x: (v.midX - size.width / 2).rounded(), y: (v.minY + min(38, max(0, v.height - size.height))).rounded())
    }

    /// Centre the panel in the usable area of the current display, including
    /// displays whose origin is negative. Large panels stay below the menu bar.
    public static func floatingOrigin(size: CGSize, visibleFrame v: CGRect) -> CGPoint {
        CGPoint(x: (v.midX - size.width / 2).rounded(),
                y: min(v.midY - size.height / 2, v.maxY - size.height).rounded())
    }
}
