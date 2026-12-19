import AppKit
import FreefallClient
import FreefallCore
import SwiftUI

/// The panel never takes the keyboard unless the user clicks Edit.
final class CaptionPanel: NSPanel {
    var editing = false
    override var canBecomeKey: Bool { editing }
    override var canBecomeMain: Bool { false }
}

struct SpeechCaptionView: View {
    @ObservedObject var state: AppState
    @FocusState private var focused: Bool
    static let size = CGSize(width: 304, height: 106)

    var body: some View {
        if let c = state.speechCaption {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 9) {
                    Image(systemName: c.isFinal ? "checkmark.circle.fill" : "waveform")
                    Text(!c.isFinal ? tr("语音字幕", "Dictation") : c.requiresReview ? tr("核对语音", "Review") : tr("即将发送", "Sending"))
                        .fontWeight(.semibold)
                    Spacer()
                    if c.isFinal {
                        if c.phase != .editing {
                            Button(tr("编辑", "Edit")) { state.editCaption(id: c.id) }
                        }
                        Button(state.dictationIsCorrection ? tr("下一步", "Next") : c.requiresReview ? tr("确认", "Confirm") : tr("立即发送", "Send now")) { state.confirmCaption(id: c.id) }
                            .disabled(c.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .fontWeight(.semibold)
                    }
                    Button(tr("取消", "Cancel")) {
                        if state.dictationID == c.id { state.cancelDictation() }
                    }
                }
                .foregroundStyle(OB.accentText).buttonStyle(.plain).font(.system(size: 12))
                if c.phase == .editing {
                    TextField(tr("编辑听写", "Edit dictation"), text: Binding(
                        get: { state.liveTranscript },
                        set: { if state.dictationID == c.id { state.speechCaption?.replace($0) } }
                    ), axis: .vertical)
                    .lineLimit(1...3).textFieldStyle(.plain).focused($focused)
                    .onAppear { DispatchQueue.main.async { focused = true } }
                } else if c.text.isEmpty {
                    Text(state.voiceStaysLocal
                         ? tr("正在本机转写…", "Transcribing locally…")
                         : tr("等待所选语音服务转写…", "Waiting for transcription…"))
                        .foregroundStyle(OB.ink2)
                } else {
                    // Bound layout work without clipping the editable final.
                    (Text(String(c.stable.suffix(160))).foregroundColor(OB.ink) +
                     Text(String(c.tentative.suffix(160))).foregroundColor(OB.ink2))
                        .lineLimit(3).truncationMode(.head)
                }
                Spacer(minLength: 0)
            }
            .font(.system(size: 14)).foregroundStyle(OB.ink)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
            .background(Color(nsColor: NSColor(hex: c.isFinal ? 0xEFF8F2 : 0xFFFCF5)), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(OB.lineStrong))
            .environment(\.colorScheme, .light)
            .onExitCommand { if state.dictationID == c.id { state.cancelDictation() } }
        }
    }
}

extension AppDelegate {
    @objc func barMoved(_ note: Notification) { positionCaption() }

    func positionCaption() {
        guard let panel = captionPanel, state.speechCaption != nil else { return }
        let bar = floatingBar.flatMap { $0.isVisible ? $0 : nil }
        guard let screen = bar?.screen ?? NSScreen.main else { return }
        let work = screen.visibleFrame
        let anchor = bar?.frame ?? CGRect(x: work.midX, y: work.minY + 12, width: 0, height: 0)
        panel.setFrameOrigin(SpeechCaption.origin(bar: anchor, size: panel.frame.size, work: work))
    }

    func refreshCaption() {
        guard let c = state.speechCaption else {
            captionPanel?.orderOut(nil)
            captionPanel?.editing = false
            OwnWindows.setCaptionVisible(false)
            for token in captionEscape { NSEvent.removeMonitor(token) }
            captionEscape.removeAll()
            return
        }
        if captionPanel == nil {
            let panel = CaptionPanel(contentRect: CGRect(origin: .zero, size: SpeechCaptionView.size),
                                     styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.contentView = NSHostingView(rootView: SpeechCaptionView(state: state))
            panel.becomesKeyOnlyIfNeeded = true
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.level = .floating
            panel.hasShadow = true
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.sharingType = .none
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            captionPanel = panel
        }
        guard let panel = captionPanel else { return }
        if !panel.isVisible {
            OwnWindows.setCaptionVisible(true)
            OwnWindows.set(panel.windowNumber, ignoresMouseEvents: false)
            panel.setContentSize(SpeechCaptionView.size)
            positionCaption()
            panel.orderFrontRegardless()
            // Esc also cancels local speech before a session/input tap exists.
            // Observe only for this recording, never request new permissions.
            let id = c.id
            if let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] key in
                if key.keyCode == 53, self?.state.dictationID == id { self?.state.cancelDictation() }
            }) { captionEscape.append(global) }
            if let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] key in
                if key.keyCode == 53, self?.state.dictationID == id {
                    self?.state.cancelDictation()
                    return nil
                }
                return key
            }) { captionEscape.append(local) }
        }
        if c.phase == .editing && !panel.editing {
            panel.editing = true
            panel.makeKeyAndOrderFront(nil)
        }
    }
}
