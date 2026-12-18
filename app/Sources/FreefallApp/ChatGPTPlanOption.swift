import Foundation
import FreefallClient
import FreefallCore
import SwiftUI

/// tr("使用我的 ChatGPT 订阅", "Use my ChatGPT plan") for Settings and onboarding. Off by default: it is
/// on only while the provider is ChatGPT plan, which the user picks.
extension AppState {
    var useChatGPTPlan: Bool { provider == ChatGPTPlan.providerName }

    func setUseChatGPTPlan(_ on: Bool) {
        guard on != useChatGPTPlan else { return }
        if on {
            defaults.set(provider, forKey: "providerBeforeChatGPT")
            defaults.set(model, forKey: "modelBeforeChatGPT")
            provider = ChatGPTPlan.providerName
            model = BrainLaunch.provider(named: provider).defaultModel
        } else {
            // Never back to the Demo model: the user already chose a real one.
            let before = defaults.string(forKey: "providerBeforeChatGPT")
            provider = ModelChoice.providerAfterChatGPTOff(previous: before)
            model = (provider == before ? defaults.string(forKey: "modelBeforeChatGPT") : nil)
                ?? BrainLaunch.provider(named: provider).defaultModel
        }
        brainSettingsChanged()
    }

    /// What the popover offers while the selected model cannot do real work
    /// (the Demo model, or a provider with no key): the ChatGPT plan when the
    /// Codex CLI is signed in, else a provider whose key is saved, else Settings.
    var modelOffer: ModelChoice.Offer? {
        ModelChoice.offer(provider: provider, chatgpt: chatgptSignIn, keySaved: keyIsSaved)
    }

    /// The offer's button. Returns false when there is nothing to switch to
    /// (the caller opens Settings > Models). A new company gets the
    /// disclosure again before any frame goes to it (connect() waits for it).
    @discardableResult
    func acceptModelOffer() -> Bool {
        guard let name = modelOffer?.provider else { return false }
        if name == ChatGPTPlan.providerName {
            setUseChatGPTPlan(true)
        } else {
            provider = name
            model = BrainLaunch.provider(named: name).defaultModel
            brainSettingsChanged()
        }
        if session == nil { connect() }
        return true
    }

    /// A key was saved for `account`. On the Demo model this selects that
    /// key's provider, so Demo never silently stays on; then the brain restarts.
    func keySaved(account: String) {
        AppState.keyPresence.clear()
        if let name = ModelChoice.providerAfterSavingKey(current: provider, account: account) {
            provider = name
            model = BrainLaunch.provider(named: name).defaultModel
        }
        brainSettingsChanged()
    }

    func checkChatGPTPlan() {
        if planProcess == nil { runPlanHelper(login: false) }
    }

    func loginChatGPT() {
        if planLoginRunning { cancelPlanLogin(); return }
        cancelPlanLogin()
        let prompt = NSAlert()
        prompt.messageText = tr("登录 ChatGPT", "Sign in to ChatGPT")
        prompt.informativeText = tr("需要时会从 OpenAI 下载并校验约 120 MB 的 Codex 组件，再打开浏览器授权。登录后使用订阅的 Codex 额度。",
                                    "If needed, download and verify the official Codex component (about 120 MB), then sign in through your browser. Uses your Codex allowance.")
        prompt.addButton(withTitle: tr("继续", "Continue"))
        prompt.addButton(withTitle: tr("取消", "Cancel"))
        guard prompt.runModal() == .alertFirstButtonReturn else { return }
        runPlanHelper(login: true)
    }

    func cancelPlanLogin() {
        if let p = planProcess, p.isRunning { p.terminate() }
        planProcess = nil
        planLoginRunning = false
        if !chatgptSignIn.usable { chatgptSignIn = .signedOut }
    }

    private func runPlanHelper(login: Bool) {
        let process = Process()
        let before = provider
        do {
            let cmd = try BrainLaunch.pythonCommand(
                ["-I", "-B", "-m", "freefall.providers.plan_login", login ? "login" : "status"],
                install: BrainProcess.readInstall(), bundlePath: Bundle.main.bundlePath,
                uvCandidates: BrainProcess.uvCandidates, exists: { FileManager.default.fileExists(atPath: $0) })
            process.executableURL = URL(fileURLWithPath: cmd.executable)
            process.arguments = cmd.arguments
            process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
            process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasSuffix("_API_KEY") }
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { [weak self] task in
                DispatchQueue.main.async {
                    guard let self, self.planProcess === task else { return }
                    self.planProcess = nil
                    self.planLoginRunning = false
                    self.chatgptSignIn = .fromHelper(task.terminationStatus)
                    if login && self.chatgptSignIn.usable && self.provider == before {
                        self.setUseChatGPTPlan(true)
                    }
                }
            }
            planProcess = process
            planLoginRunning = login
            try process.run()
        } catch {
            planProcess = nil
            planLoginRunning = false
            chatgptSignIn = .failed
        }
    }

    var loginLabel: String {
        planLoginRunning ? tr("取消登录", "Cancel sign-in") : tr("登录 ChatGPT", "Sign in to ChatGPT")
    }

    var planSummary: String {
        planLoginRunning ? tr("正在准备，请在浏览器中授权…", "Preparing sign-in. Continue in your browser…") : chatgptSignIn.summary
    }
}

/// The option row: toggle, one-line explanation, detected state.
struct ChatGPTPlanRow: View {
    @ObservedObject var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { state.useChatGPTPlan }, set: { state.setUseChatGPTPlan($0) })) {
                Text(tr("使用我的 ChatGPT 订阅", "Use my ChatGPT plan"))
            }
            .disabled(!state.useChatGPTPlan && !state.chatgptSignIn.usable)
            .accessibilityHint(ChatGPTPlan.explainer)
            Text(ChatGPTPlan.explainer).font(T.callout).foregroundStyle(P.ink2)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Image(systemName: state.chatgptSignIn.usable ? "checkmark.circle.fill" : "info.circle")
                    .foregroundStyle(state.chatgptSignIn.usable ? P.landed : P.ink3).font(.system(size: 11))
                Text(state.planSummary).font(T.caption).foregroundStyle(P.ink3)
                if !state.chatgptSignIn.usable {
                    Button(state.loginLabel) { state.loginChatGPT() }.buttonStyle(LinkButton())
                }
                Button(tr("重新检查", "Check again")) { state.checkChatGPTPlan() }.buttonStyle(LinkButton())
            }
        }
        .onAppear { if state.chatgptSignIn == .unchecked { state.checkChatGPTPlan() } }
    }
}
