import AVFoundation
import Foundation
import FreefallClient
import FreefallCore
import Testing
@testable import FreefallApp

@MainActor
private func dictationState() -> AppState {
    let state = onboardingState()
    state.macMandarin = true
    state.status = .connecting // queue text; don't start a session
    state.micPermission = { .authorized }
    state.startMicrophone = {}
    state.stopMicrophone = {}
    return state
}

@MainActor
@Test func releasingTheKeyQueuesOnlyRecognizedTextOnce() async {
    let s = dictationState()
    s.draft = "保留草稿"
    var starts = 0
    var stops = 0
    s.startMicrophone = { starts += 1 }
    s.stopMicrophone = { stops += 1 }
    s.recognizeMandarin = { audio in
        #expect(audio == Data([1, 2]))
        return "明天开会"
    }
    s.startListening()
    s.startListening()
    #expect(s.listening && s.voiceStaysLocal)
    #expect(s.overlay.model.state == .listening)
    s.mic.onChunk?(Data([1, 2]))
    s.stopListening()
    let task = s.recognition
    s.stopListening()
    await task?.value
    #expect(starts == 1 && stops == 1)
    #expect(!s.listening && !s.transcribing && s.mic.onChunk == nil)
    #expect(s.pendingText.map(\.text) == ["明天开会"])
    #expect(s.draft == "保留草稿")
    #expect(s.audioSeq == 0 && s.session == nil)
}

@MainActor
@Test func lostReleaseAndStaleTimeoutNeverSubmitAudio() throws {
    let s = dictationState()
    var stops = 0
    s.stopMicrophone = { stops += 1 }
    s.startListening()
    let first = try #require(s.dictationID)
    s.mic.onChunk?(Data([1, 2]))
    s.expireDictation(first)
    #expect(!s.listening && s.overlay.model.state == .error)
    #expect(s.activeClip == nil && s.pendingText.isEmpty)
    s.startListening()
    s.expireDictation(first)
    #expect(s.listening)
    s.overlay.model.onStop?()
    #expect(!s.listening && stops == 2 && s.pendingText.isEmpty)
}

@MainActor
@Test func cancellationInvalidatesLateTranscripts() async {
    let s = dictationState()
    s.recognizeMandarin = { _ in "绝不能执行" }
    s.startListening()
    s.mic.onChunk?(Data([1, 2]))
    s.stopListening()
    let task = s.recognition
    s.cancelDictation()
    await task?.value
    #expect(!s.transcribing && !s.listening && s.pendingText.isEmpty)
    #expect(s.overlay.model.state == .idle)
}

@MainActor
@Test func missingConsentOrPermissionAndSilenceDoNotSend() {
    let s = dictationState()
    s.startListening()
    s.stopListening()
    #expect(!s.listening && s.overlay.model.state == .error)
    s.micPermission = { .denied }
    s.startListening()
    #expect(!s.listening && s.voiceFeedback != nil)
    s.micPermission = { .authorized }
    s.consent = Disclosure.Consent()
    s.startListening()
    #expect(!s.listening && s.needsDisclosure)
    s.submitTranscript("打开备忘录")
    #expect(s.pendingText.isEmpty)
}

@MainActor
@Test func spokenStopCancelsInsteadOfStartingATask() {
    let s = dictationState()
    s.pendingText = ["pending"]
    s.submitTranscript("停止。")
    #expect(s.pendingText.isEmpty && s.overlay.model.state == .paused)
    s.submitTranscript("停止计时器。")
    #expect(s.pendingText.map(\.text) == ["停止计时器。"])
}

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVING_MANDARIN_FIXTURE"] != nil))
func mandarinClipReachesTheRequestQueueWithoutAServer() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["SKYDIVING_MANDARIN_FIXTURE"])
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let audio = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
    try file.read(into: audio)
    let state = dictationState()
    state.startListening()
    state.mic.handle(audio)
    state.stopListening()
    await state.recognition?.value
    #expect(!state.listening && !state.transcribing)
    #expect(state.pendingText.count == 1)
    let text = try #require(state.pendingText.first?.text)
    #expect(text.contains("明天") && text.contains("开会"))
    #expect(state.audioSeq == 0 && state.session == nil)
}

@MainActor
@Test func localSpeechNeverOverridesPendingApproval() async {
    let s = dictationState()
    s.startListening()
    let model = s.overlay.model
    let tip = model.pose.tip
    model.advance(pointer: CGPoint(x: tip.x + 200, y: tip.y + 100))
    #expect(model.pose.tip == tip) // the stop button stays reachable
    s.mic.onChunk?(Data([1, 2]))
    model.requestConfirm(id: "pending", summary: "Send", countdown: 20)
    s.stopListening()
    #expect(!s.listening && !s.transcribing)
    s.submitTranscript("发送")
    #expect(model.state == .waiting && model.confirm?.id == "pending")
    #expect(s.pendingText.isEmpty)
}

@MainActor
@Test func recognitionTimeoutAndFailedConnectionLeaveNoStaleThinkingLabel() async throws {
    let s = dictationState()
    s.recognizeMandarin = { _ in "迟到的结果" }
    s.startListening()
    s.mic.onChunk?(Data([1, 2]))
    s.stopListening()
    let task = s.recognition
    let id = try #require(s.dictationID)
    s.expireDictation(id)
    await task?.value
    #expect(s.overlay.model.state == .error && !s.transcribing && s.pendingText.isEmpty)
    s.submitTranscript("今天开会")
    #expect(s.overlay.model.state == .thinking)
    s.failPending("Failed to connect")
    #expect(s.overlay.model.state == .error && s.pendingText.isEmpty)
}

@MainActor
@Test func chineseSetupPrefersLocalMandarinAndHonorsAnExplicitOptOut() {
    let suite = "dev.realfoye.skydiving.voice-settings-test"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    defer { defaults.removePersistentDomain(forName: suite) }
    let s = Lang.$override.withValue(.english) { AppState(store: defaults) }
    #expect(!s.macMandarin)
    Lang.$override.withValue(.chinese) {
        s.adoptMandarinIfNeeded()
        #expect(s.macMandarin)
        s.macMandarin = false
        s.adoptMandarinIfNeeded()
        #expect(!s.macMandarin && !AppState(store: defaults).macMandarin)
    }
}

@MainActor
@Test func strayKeyUpCannotSubmitAClickRecording() async {
    let s = dictationState()
    s.recognizeMandarin = { _ in "明天开会" }
    s.startListening(from: .button)
    s.mic.onChunk?(Data([1, 2]))
    s.stopListening()
    #expect(s.listening && s.pendingText.isEmpty)
    s.stopListening(from: .button)
    await s.recognition?.value
    #expect(!s.listening && s.pendingText.map(\.text) == ["明天开会"])
    s.startMicrophone = { throw AVError(.deviceNotConnected) }
    s.startListening()
    #expect(s.overlay.model.state == .error && s.activeClip == nil && !s.listening)
}
