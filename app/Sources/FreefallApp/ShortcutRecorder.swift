import AppKit
import FreefallCore
import SwiftUI

/// Temporarily release our Carbon registrations so the recorder receives even
/// a key that was already bound. Always restore them when the recorder leaves.
struct ShortcutRecorder: View {
    @ObservedObject var state: AppState
    var current: Shortcut?
    var others: [Shortcut?]
    var clearable: Bool
    var onSet: (Shortcut?) -> Void

    @ViewState private var recording = false
    @ViewState private var monitor: Any?
    @ViewState private var problem: String?

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            HStack(spacing: 7) {
                Button { recording ? stop() : start() } label: {
                    Keycap(text: recording ? tr("按下组合键", "Press keys") : current?.display ?? tr("未设置", "None"))
                }.buttonStyle(.plain)
                Button(recording ? tr("取消", "Cancel") : tr("修改", "Change")) { recording ? stop() : start() }
                if clearable, current != nil, !recording {
                    Button(tr("移除", "Remove")) { problem = nil; onSet(nil) }
                }
            }
            if !clearable {
                HStack(spacing: 6) {
                    ForEach(["control+shift+space", "shift+option+space", "option+cmd+k"], id: \.self) { name in
                        if let key = Shortcut(name) {
                            Button { choose(key) } label: { Keycap(text: key.display) }.buttonStyle(.plain)
                                .accessibilityLabel(key.words).disabled(key == current)
                        }
                    }
                }
                .controlSize(.small)
            }
            if recording {
                Text(tr("按住 ⌃、⌥ 或 ⌘ 再按一个键。Esc 取消。", "Hold ⌃, ⌥ or ⌘ and press a key. Esc cancels."))
                    .font(T.caption).foregroundStyle(OB.accentText)
            }
            if let problem {
                Text(problem).font(T.caption).foregroundStyle(P.cutaway)
                    .multilineTextAlignment(.trailing).frame(maxWidth: 300, alignment: .trailing)
            }
        }
        .buttonStyle(LinkButton())
        .disabled((state.recordingShortcut && !recording) || state.localBusy || state.listening || state.live)
        .onDisappear { stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in stop() }
    }

    func choose(_ key: Shortcut) {
        if !recording { recording = true; state.recordingShortcut = true }
        let why = state.shortcutProblem(key, others: others.compactMap { $0 })
        problem = why
        if why == nil { onSet(key) }
        stop()
    }

    func start() {
        problem = nil
        recording = true
        state.recordingShortcut = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            guard !e.isARepeat else { return nil }
            let s = Shortcut(keyCode: e.keyCode, modifiers: Shortcut.modifiers(fromFlags: UInt64(e.modifierFlags.rawValue)))
            if s.keyCode == Shortcut.escapeKeyCode && s.modifiers.isEmpty { stop() } else { choose(s) }
            return nil
        }
        if monitor == nil {
            problem = tr("无法录制，请用下方预设。", "Recording unavailable. Try a preset.")
            stop()
        }
    }

    func stop() {
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        if recording { recording = false; state.recordingShortcut = false }
    }
}
