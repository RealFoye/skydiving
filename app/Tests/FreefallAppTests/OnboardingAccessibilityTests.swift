import AppKit
import FreefallClient
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

// MARK: - Contrast (WCAG 2.1 AA)

@Test func onboardingTextMeetsAAContrastInLightAndDark() {
    #expect(abs(OB.contrast(0x000000, 0xFFFFFF) - 21) < 0.01)
    for p in OB.textPairs {
        let light = OB.contrast(p.text.light, p.on.light)
        let dark = OB.contrast(p.text.dark, p.on.dark)
        #expect(light >= 4.5, "\(p.name), light: \(light)")
        #expect(dark >= 4.5, "\(p.name), dark: \(dark)")
    }
}

@Test func heroTextAndControlsStandOut() {
    // The welcome's words sit on the sky; every stop of it passes AA.
    for stop in OB.skyLight { #expect(OB.contrast(OB.heroInkHex.light, stop) >= 4.5) }
    for stop in OB.skyDark { #expect(OB.contrast(OB.heroInkHex.dark, stop) >= 4.5) }
    // Buttons and selected borders against the page: 3:1 for non-text (WCAG 1.4.11).
    #expect(OB.contrast(OB.actionHex.light, OB.surfaceHex.light) >= 3)
    #expect(OB.contrast(OB.actionHex.dark, OB.surfaceHex.dark) >= 3)
    #expect(OB.contrast(OB.okHex.light, OB.cardHex.light) >= 3)
    #expect(OB.contrast(OB.okHex.dark, OB.cardHex.dark) >= 3)
}

// MARK: - VoiceOver labels on every screen
//
// SwiftUI builds its AppKit accessibility tree only for a connected
// accessibility client, so a test process sees an empty tree. Instead every
// onboarding control sets its label and hint through `obControl` (and every
// heading or status through `obLabel`), which records what it set while the
// real view body runs. Each screen is rendered once and the record checked.

/// A test suite's preferences must not be combined with real task history
/// or remembered instructions. Keep the production store defaults intact.
func isolatedAppState(_ store: UserDefaults) -> AppState {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    return AppState(store: store, memory: MemoryStore(directory: folder), history: .transient,
                    keyExists: { _ in false }, localEndpoint: { nil })
}

@MainActor
func onboardingState() -> AppState {
    KeychainStore.service = "ai.freefall.onboarding-tests"  // never the real keys
    let suite = "dev.realfoye.skydiving.onboarding-tests"
    let store = UserDefaults(suiteName: suite)!  // never the real settings
    store.removePersistentDomain(forName: suite)
    let s = isolatedAppState(store)
    s.keyIsSaved = { _ in false }
    s.chatgptSignIn = .missing  // no `codex` process in tests
    s.provider = "OpenAI"
    s.model = "gpt-6-luna"
    s.captureMode = .screen
    s.voiceOn = true
    s.macMandarin = false
    s.consent = Disclosure.Consent(accepted: Set(s.recipients(includeLive: false)))
    s.documentRunner = { _ in }  // never write a real file or open Word in tests
    return s
}

/// Renders one screen and returns what it gave VoiceOver. Yields the main
/// actor first, so tests in other suites waiting on the main queue keep running.
@MainActor
func spoken(_ step: OnboardingStep, _ state: AppState) async -> [OBAccessibilityLog.Entry] {
    try? await Task.sleep(nanoseconds: 2_000_000)
    _ = NSApplication.shared
    OBAccessibilityLog.entries = []
    OBAccessibilityLog.recording = true
    defer { OBAccessibilityLog.recording = false }
    let r = ImageRenderer(content: OnboardingView(state: state, flow: .walked(to: step), previewGrants: [true, false, false]).environment(\.onboardingStatic, true))
    r.scale = 0.25  // only the view bodies matter here, not the pixels
    let image = r.cgImage
    #expect(image != nil, "\(step.name): did not render")
    return OBAccessibilityLog.entries
}

/// What each screen must give VoiceOver, controls and text.
let expectedLabels: [OnboardingStep: [String]] = [
    .welcome: ["Skydiving", "Get started"],
    .model: ["Step 2 of 7 · Pick a model", "Pick your model", "ChatGPT plan", "OpenAI key", "Other providers", "Fully local",
             "OpenAI API key", "Save key", "Model name", "Just looking? Use the Demo model", "Back", "Skip", "Continue"],
    .share: ["Step 3 of 7 · Where data goes", "What is sent, and to whom", "Skydiving sends your screen",
             "Share: Whole screen", "Share: Private mode: one app", "Back", "I understand"],
    .permissions: ["Let it see, and let it click.", "Accessibility: ", "Screen Recording: ", "Microphone: ", "Back", "Keep descending"],
    .voice: ["On-device Mandarin", "Hold to talk, release to send", "to talk, in any app", "Speech to text: On this Mac", "Speech to text: Cloud",
             "Also speak replies", "Reply voice: On this Mac", "Reply voice: OpenAI", "Play a test reply", "Skip", "Continue"],
    .modes: ["How it works with you", "Background", "Show me", "Rehearse", "Take over", "Private mode", "Press Escape twice to stop everything",
             "asks before sending, deleting, buying, paying or using pointer coordinates", "Enter passwords yourself", "Skip", "Continue"],
    .firstTry: ["Try it safely", "Show me", "Practice: ", "on your screen", "to open Skydiving from any app", "Open Skydiving at login",
                "Remember my recent tasks", "Back", "Done"],
]

let expectedChinese: [OnboardingStep: [String]] = [
    .welcome: ["Skydiving", "开始设置", "界面语言: 跟随系统"],
    .model: ["选一个模型", "ChatGPT 订阅", "OpenAI 密钥", "其他服务商", "本机模型", "OpenAI API 密钥", "保存密钥",
             "模型名称", "先试试演示模型", "上一步", "跳过", "继续"],
    .share: ["哪些数据会发给谁", "Skydiving 运行时", "共享范围: 整个屏幕", "共享范围: 私密模式 · 单个应用", "上一步", "我已了解并同意"],
    .permissions: ["让它看得见", "辅助功能: 已开启", "屏幕录制: 未开启", "麦克风: 未开启", "在系统设置中开启屏幕录制", "上一步", "继续下降"],
    .voice: ["本机普通话识别", "按住说话，松开发送", "在任意应用里按住", "语音转文字: 在本机", "语音转文字: 云端", "朗读回复", "回复使用的声音: 在本机",
             "回复使用的声音: OpenAI", "试听回复", "跳过", "继续"],
    .modes: ["四种工作方式", "后台", "指引", "演练", "接管", "私密模式", "连按两次 Escape", "按坐标操作前会请你确认", "密码请自行输入", "跳过", "继续"],
    .firstTry: ["着陆，试一次", "看演示", "练习：", "在你的屏幕上演练", "打开 Skydiving", "登录时打开 Skydiving", "记住我最近的任务", "上一步", "完成"],
]

@MainActor
@Test(arguments: [UILanguageChoice.english, .chinese])
func everyOnboardingScreenGivesVoiceOverLabelsAndHints(_ language: UILanguageChoice) async {
    await Lang.$override.withValue(language) {
        let state = onboardingState()
        let expected = language == .chinese ? expectedChinese : expectedLabels
        for step in OnboardingStep.allCases {
            let entries = await spoken(step, state)
            let labels = entries.map(\.label)
            #expect(entries.contains { $0.control }, "\(step.name): no controls")
            let position = OnboardingFlow.walked(to: step).position
            #expect(labels.contains("\(position) · \(step.name) · \(step.altitude) m"))
            for want in (expected[step] ?? []) + ["简体中文", "English", tr("界面语言: 系统", "Language: System")] {
                #expect(labels.contains { $0.contains(want) }, "\(step.name): nothing labelled \"\(want)\"")
            }
            for e in entries {
                #expect(!e.label.isEmpty, "\(step.name): an element with no label")
                guard e.control else { continue }
                #expect(!(e.hint ?? "").isEmpty, "\(step.name): \"\(e.label)\" has no hint")
                let containsHan = { (s: String) in s.replacingOccurrences(of: "简体中文", with: "").range(of: #"[一-龥]"#, options: .regularExpression) != nil }
                #expect(containsHan(e.hint ?? "") == (language == .chinese), "\(step.name) · \(e.label) · \(e.hint ?? "")")
                if !e.label.contains("简体中文") {
                    #expect(containsHan(e.label) == (language == .chinese), "\(step.name) · \(e.label)")
                }
            }
        }
    }
}

@MainActor
@Test(arguments: [UILanguageChoice.english, .chinese])
func skipIsNeverOfferedOnTheDisclosureOrPermissions(_ language: UILanguageChoice) async {
    await Lang.$override.withValue(language) {
        let state = onboardingState()
        for step in OnboardingStep.allCases {
            let offersSkip = await spoken(step, state).contains { $0.control && $0.label == tr("跳过", "Skip") }
            #expect(offersSkip == OnboardingFlow.walked(to: step).canSkip, "\(step.name)")
            if step == .share || step == .permissions { #expect(!offersSkip, "\(step.name) offers Skip") }
        }
    }
}

@MainActor
@Test func theDisclosureShownIsTheDisclosureTextWordForWord() async {
    let state = onboardingState()
    let consent = state.consent
    for language in [UILanguageChoice.chinese, .english] {
        await Lang.$override.withValue(language) {
            let entries = await spoken(.share, state)
            #expect(entries.contains { $0.label == state.disclosureText })
            #expect(state.consent == consent)
        }
    }
}

@Test func onboardingLanguagesAndAltitudes() {
    #expect(OnboardingStep.allCases.map(\.altitude) == [4000, 3400, 2800, 2200, 1600, 1000, 0])
    #expect(Lang.resolve(.system, preferred: ["zh-Hans-CN", "en"]))
    #expect(!Lang.resolve(.system, preferred: ["en", "zh-Hans"]))
    #expect(!Lang.resolve(.english, preferred: ["zh"]))
    #expect(Lang.resolve(.chinese, preferred: []))
    let flow = OnboardingFlow.walked(to: .permissions)
    Lang.$override.withValue(.chinese) {
        #expect(flow.position == "第 4 步，共 7 步")
        #expect(GuidePhase.done.caption.contains("找到"))
    }
    #expect(flow.position == "Step 4 of 7")
    #expect(flow.seen == [.welcome, .model, .share, .permissions])
}
