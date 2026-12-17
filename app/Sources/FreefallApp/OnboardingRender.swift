import AppKit
import FreefallClient
import FreefallCore
import SwiftUI

/// `FreefallApp --render-onboarding DIR`: every onboarding screen to PNG with
/// SwiftUI's ImageRenderer, light and dark, at 2x. Needs no visible screen,
/// no window server capture, no brain, no microphone. A throwaway Keychain
/// service is used so no real key is read, and settings live in a throwaway suite.
@MainActor
enum OnboardingRender {
    struct Shot {
        let name: String
        let step: OnboardingStep
        var guide: GuidePhase = .idle
        var setup: (AppState) -> Void = { _ in }
        /// Accessibility, Screen Recording, Microphone; nil = this Mac's real state.
        var grants: [Bool]? = [true, false, false]
    }

    nonisolated static func step(named n: String) -> OnboardingStep {
        switch n {
        case "model": return .model
        case "share": return .share
        case "permissions": return .permissions
        case "voice": return .voice
        case "modes": return .modes
        case "try": return .firstTry
        default: return .welcome
        }
    }

    static let shots: [Shot] = [
        Shot(name: "1-welcome", step: .welcome),
        Shot(name: "2-model", step: .model),
        Shot(name: "2-model-chatgpt", step: .model) { s in
            s.chatgptSignIn = .chatgpt
            s.provider = ChatGPTPlan.providerName
            s.model = BrainLaunch.provider(named: s.provider).defaultModel
        },
        Shot(name: "2-model-local", step: .model) { s in s.provider = "Local"; s.model = "qwen2.5vl:7b" },
        Shot(name: "3-share", step: .share),
        Shot(name: "3-share-private", step: .share) { s in s.captureMode = .app; s.privateApp = "Safari" },
        Shot(name: "4-permissions", step: .permissions),
        Shot(name: "4-permissions-all", step: .permissions, grants: [true, true, true]),
        Shot(name: "5-voice", step: .voice),
        Shot(name: "5-voice-other", step: .voice) { $0.macMandarin = false },
        Shot(name: "5-voice-spoken", step: .voice) { s in s.voiceOn = true },
        Shot(name: "6-modes", step: .modes),
        Shot(name: "7-try", step: .firstTry),
        Shot(name: "7-try-asked", step: .firstTry, guide: .asked),
        Shot(name: "7-try-typing", step: .firstTry, guide: .typing),
        Shot(name: "7-try-done", step: .firstTry, guide: .done),
    ]

    /// A fresh state shaped like a first launch: OpenAI picked, no key, Live
    /// off, consent given (so the later steps show their normal state).
    static func reset(_ s: AppState) {
        s.keyIsSaved = { _ in false }  // a first launch: no key saved, no Keychain read
        s.provider = "OpenAI"
        s.model = "gpt-6-luna"
        s.chatgptSignIn = .missing
        s.captureMode = .screen
        s.privateApp = ""
        s.mode = .background
        s.voiceOn = false
        s.voiceEngine = .system
        s.voiceLocal = false
        s.macMandarin = Lang.isChinese
        s.demo = .idle
        s.consent = Disclosure.Consent(accepted: Set(s.recipients(includeLive: false)))
    }

    static func run(to dir: String) -> Bool {
        KeychainStore.service = "ai.freefall.onboarding-render"
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let out = URL(fileURLWithPath: dir)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        // Settings in a throwaway suite, removed afterwards: the user's own are never read or written.
        guard let store = UserDefaults(suiteName: suite) else { return false }
        store.removePersistentDomain(forName: suite)
        AppState.store = store
        HistoryStore.enabled = false
        defer { store.removePersistentDomain(forName: suite) }
        let state = AppState.shared
        var ok = true
        for language in [UILanguageChoice.chinese, .english] {
            let rendered = Lang.$override.withValue(language) {
                renderShots(state, app: app, out: out.appendingPathComponent(Lang.code))
            }
            ok = ok && rendered
        }
        return ok
    }

    static func renderShots(_ state: AppState, app: NSApplication, out: URL) -> Bool {
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var ok = true
        for shot in shots {
            for scheme in [ColorScheme.light, .dark] {
                reset(state)
                shot.setup(state)
                let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
                app.appearance = appearance
                let view = OnboardingView(state: state, flow: .walked(to: shot.step), guide: shot.guide,
                                          previewGrants: shot.grants)
                    .environment(\.onboardingStatic, true)
                    .environment(\.colorScheme, scheme)
                let r = ImageRenderer(content: view)
                r.scale = 2
                var image: CGImage?
                (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance { image = r.cgImage }
                let file = out.appendingPathComponent("\(shot.name)-\(scheme == .dark ? "dark" : "light").png")
                guard let image, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
                      (try? png.write(to: file)) != nil else {
                    print("failed \(file.path)")
                    ok = false
                    continue
                }
                print(file.path)
            }
        }
        for scheme in [ColorScheme.light, .dark] {
            reset(state)
            state.provider = ChatGPTPlan.providerName
            state.chatgptSignIn = .chatgpt
            state.model = BrainLaunch.provider(named: state.provider).defaultModel
            state.draft = tr("在备忘录里新建一条，写上明天 9 点开会", "New note in Notes: meeting tomorrow at 9")
            state.tasks = [
                TaskRecord(id: "1", title: tr("测试一下", "Quick test"), state: "done", started: Date(timeIntervalSince1970: 34020), mode: "dry-run"),
                TaskRecord(id: "2", title: tr("把这页网页存成 PDF 放到桌面", "Save this page as a PDF on the Desktop"), state: "done", started: Date(timeIntervalSince1970: 33020), mode: "background")
            ]
            let chat = AppState(store: state.defaults)
            chat.deliveryRequested = true
            chat.chatDraft = ChatDraft(kind: .group, recipient: tr("周末骑行群", "Weekend riders"), body: tr("明早九点见！", "See you at nine!"))
            let correction = AppState(store: state.defaults)
            correction.deliveryRequested = true
            correction.chatDraft = ChatDraft(kind: .group, recipient: tr("周某奇行群", "Weekend ryders"), body: tr("明天见", "See you tomorrow"))
            correction.reviewInput = tr("给周某奇行群发消息说明天见", "Message Weekend ryders, see you tomorrow")
            correction.nameSuggestions = [tr("周末骑行群", "Weekend riders")]
            let speaking = AppState(store: state.defaults)
            speaking.listening = true
            speaking.talkTrigger = .button
            let notes = AppState(store: state.defaults)
            notes.documentDraft = DocumentDraft(kind: .notesDrawing, body: "")
            let stopped = AppState(store: state.defaults)
            stopped.floatingNotice = .failure(tr("无法确认操作结果。请先检查目标应用，避免重复执行。", "Task ended without verification"))
            let previews: [(String, AnyView)] = [
                ("floating-error", AnyView(FloatingBar(state: stopped).padding(10))),
                ("error-detail", AnyView(FloatingDetail(state: stopped))),
                ("floating-wechat", AnyView(FloatingBar(state: chat).padding(10))),
                ("floating-notes", AnyView(FloatingBar(state: notes).padding(10))),
                ("notes-detail", AnyView(FloatingDetail(state: notes))),
                ("wechat-detail", AnyView(FloatingDetail(state: correction))),
                ("wechat", AnyView(DraftEditor(state: chat).frame(width: 550).padding(16).background(OB.surface))),
                ("pig", AnyView(PigDrawing().frame(width: 480, height: 390))),
                ("shortcuts", AnyView(SettingsView(state: state, pane: .shortcuts))),
                ("privacy", AnyView(SettingsView(state: state, pane: .privacy))),
                ("command", AnyView(PopoverView(state: state))),
                ("floating", AnyView(FloatingBar(state: state).padding(10))),
                ("settings", AnyView(SettingsView(state: state))),
                ("about", AnyView(SettingsView(state: state, pane: .about))),
                ("confirmation", AnyView(ConfirmPill(
                    summary: tr("点击“发送”，将当前草稿发出。", "Click Send to send the current draft."),
                    remaining: 14, total: 20, onApprove: {}, onCancel: {}).padding(18))),
                ("listening", AnyView(FloatingBar(state: speaking).padding(10)))
            ]
            let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            app.appearance = appearance
            for (name, page) in previews {
                let renderer = ImageRenderer(content: page.environment(\.onboardingStatic, true).environment(\.colorScheme, scheme))
                renderer.scale = 2
                let file = out.appendingPathComponent("\(name)-\(scheme == .dark ? "dark" : "light").png")
                guard let image = renderer.cgImage, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
                      (try? png.write(to: file)) != nil else { ok = false; continue }
                print(file.path)
            }
        }
        return ok
    }

    static let suite = "dev.realfoye.skydiving.onboarding-render"
}
