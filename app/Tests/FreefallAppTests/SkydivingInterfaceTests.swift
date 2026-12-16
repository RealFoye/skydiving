import AppKit
import FreefallClient
import FreefallCore
import SwiftUI
import Testing
@testable import FreefallApp

@MainActor
@Test func oldConfirmationOptOutDoesNotApplyToNewSessions() throws {
    let suite = "dev.realfoye.skydiving.tests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(false, forKey: "confirmRisky")
    let state = AppState(store: defaults)
    #expect(state.confirmRisky)
}

@MainActor
@Test func languageChangesKeepModeAndDraft() {
    let state = onboardingState()
    state.draft = "未提交的内容"
    state.mode = .guide
    for language in [UILanguageChoice.chinese, .english] {
        Lang.$override.withValue(language) {
            #expect(InputMode.allCases.map(\.title) == (language == .chinese ? ["演练", "后台", "接管", "指引"] : ["Rehearse", "Background", "Take over", "Show me"]))
            #expect(SettingsView.Pane.allCases.map(\.title) == (language == .chinese ? ["通用", "模型", "权限", "说话与朗读", "隐私与确认", "快捷键", "关于"] : ["General", "Model", "Permissions", "Voice", "Privacy & confirmation", "Shortcuts", "About"]))
            #expect(BuddyState(label: "Listening").word == (language == .chinese ? "正在听" : "Listening"))
            for page in [AnyView(PopoverView(state: state)), AnyView(SettingsView(state: state))] {
                let image = ImageRenderer(content: page.environment(\.onboardingStatic, true)).cgImage
                #expect(image != nil)
                #expect((image?.height ?? 0) <= 650)
            }
            #expect(state.mode == .guide)
            #expect(state.draft == "未提交的内容")
        }
    }
}
