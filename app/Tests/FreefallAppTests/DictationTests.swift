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

/// The user asked for this: the recognized text is shown, then sent with no
/// click. Removing the default (or the auto-send) must fail here.
@MainActor
@Test func aFreshInstallSendsDictationWithoutAClick() async {
    let s = dictationState()
    #expect(!s.reviewSpeech && s.releaseLabel == tr("松开发送", "Release to send"))
    s.recognizeMandarin = { _ in "用浏览器搜索今天的天气" }
    s.startListening()
    s.mic.onChunk?(Data([1, 2]))
    s.stopListening()
    for _ in 0..<1_000 {
        if s.transcriptIsFinal { break }
        await Task.yield()
    }
    #expect(s.transcriptIsFinal && !s.transcriptAwaitsReview && s.pendingText.isEmpty)
    await s.recognition?.value
    #expect(s.pendingText.map(\.text) == ["用浏览器搜索今天的天气"])
    #expect(s.speechCaption == nil && s.dictationID == nil && !s.transcribing)
}

/// Turning the setting on holds every final transcript for an explicit Confirm.
@MainActor
@Test func theReviewSettingHoldsDictationUntilConfirmed() async throws {
    let s = dictationState()
    s.reviewSpeech = true
    #expect(s.releaseLabel == tr("松开核对", "Release to review"))
    s.recognizeMandarin = { _ in "打开计算器" }
    s.startListening()
    let id = try #require(s.dictationID)
    s.mic.onChunk?(Data([1, 2]))
    s.stopListening()
    await s.recognition?.value
    #expect(s.transcriptAwaitsReview && s.pendingText.isEmpty)
    s.confirmCaption(id: id, explicit: false)
    #expect(s.pendingText.isEmpty)
    s.confirmCaption(id: id)
    #expect(s.pendingText.map(\.text) == ["打开计算器"])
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
    #expect(s.speechRetry && FloatingBar(state: s).hasDetails)
    s.startListening(from: .button)
    #expect(!s.speechRetry)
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

/// Opt-in system speech synthesis files. No recording, remote model or app interaction.
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVING_DRAFT_FIXTURES"] != nil))
func mandarinAudioReachesLocalDraftReview() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["SKYDIVING_DRAFT_FIXTURES"])
    for item in ["group", "word"] {
        let state = dictationState()
        state.mode = .background
        state.speechVocabulary = "群聊：周末骑行群"
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path + "/" + item + ".aiff"))
        let audio = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: audio)
        state.startListening()
        state.mic.handle(audio)
        state.stopListening()
        await state.recognition?.value
        if let preview = state.speechCaption {
            #expect(preview.requiresReview && state.pendingText.isEmpty && !state.hasDraft)
            state.confirmCaption(id: preview.id)
        }
        #expect(!state.listening && !state.transcribing && !state.localBusy && state.session == nil)
        #expect(state.pendingText.isEmpty && state.reviewInput != nil && state.recognitionElapsedMS != nil)
        let heard = state.reviewInput ?? state.pendingText.first?.text ?? "-"
        if item == "group" {
            if state.chatDraft?.recipient != "周末骑行群" {
                #expect(state.requiresNameChoice && state.nameSuggestions == ["周末骑行群"], "\(heard)")
                state.chooseRecipient("周末骑行群")
            }
            #expect(state.chatDraft?.kind == .group && state.chatDraft?.recipient == "周末骑行群", "\(heard)")
            #expect(state.chatDraft?.body == "明天见")
        } else {
            #expect(state.documentDraft?.kind == .newWord, "\(heard)")
            let body = try #require(state.documentDraft?.body)
            #expect(body.contains("明天") && body.contains("开会"))
        }
    }
}

@MainActor
@Test func onlyTheCurrentFinalServerClipCanPrepareOneDraft() async throws {
    let state = onboardingState()
    state.reviewSpeech = true // hold the final so the clip checks can be observed
    state.mode = .background
    state.status = .connecting
    state.macMandarin = false
    let clip = UUID()
    state.dictationID = clip
    state.speechCaption = SpeechCaption(id: clip)
    state.speechCaption?.release()
    state.dictationPointer = .init(x: 10, y: 20)
    state.transcribing = true
    func payload(_ id: UUID, final: Bool = true, role: String = "user") throws -> LiveTranscript {
        let message = Envelope(type: EventType.liveTranscript, ts: 0, data: [
            "dictation_id": .string(id.uuidString), "text": "给周末骑行群发消息说明天见",
            "role": .string(role), "final": .bool(final)])
        return try message.payload(LiveTranscript.self)
    }
    state.receiveDictation(try payload(UUID()))
    state.receiveDictation(try payload(clip, final: false))
    state.receiveDictation(try payload(clip, role: "agent"))
    #expect(state.transcribing && !state.hasDraft)
    state.receiveDictation(try payload(clip))
    await state.recognition?.value
    #expect(state.transcriptIsFinal && !state.hasDraft && state.pendingText.isEmpty)
    state.confirmCaption(id: clip)
    #expect(state.chatDraft == ChatDraft(kind: .group, recipient: "周末骑行群", body: "明天见"))
    #expect(!state.transcribing && state.dictationID == nil && state.dictationPointer == nil)
    state.discardDraft()
    state.receiveDictation(try payload(clip))
    #expect(!state.hasDraft && state.pendingText.isEmpty)
    let late = UUID()
    state.dictationID = late
    state.dictationPointer = .init(x: 11, y: 20)
    state.transcribing = true
    state.expireDictation(late)
    state.receiveDictation(try payload(late))
    #expect(!state.hasDraft && !state.transcribing && state.speechRetry && state.pendingText.isEmpty)
}

@MainActor
@Test func captionsAreLocalAndAnEditedResultMustBeConfirmedOnce() async throws {
    let state = dictationState()
    state.reviewSpeech = true
    state.recognizeMandarin = { _ in "星期一开会" }
    state.startListening()
    let clip = try #require(state.dictationID)
    state.receivePreview(id: clip, stable: "", tentative: "星期")
    state.receivePreview(id: clip, stable: "星期", tentative: "一")
    #expect(state.liveTranscript == "星期一" && !state.transcriptIsFinal)
    #expect(state.pendingText.isEmpty && state.audioSeq == 0 && state.draft.isEmpty)
    state.confirmCaption(id: clip)
    #expect(state.listening)
    state.mic.onChunk?(Data([1, 2]))
    state.stopListening()
    await state.recognition?.value
    #expect(state.liveTranscript == "星期一开会" && state.transcriptIsFinal)
    state.receivePreview(id: clip, stable: "", tentative: "过期")
    state.editCaption(id: clip)
    state.speechCaption?.replace("星期二开会 Meeting")
    state.confirmCaption(id: clip, explicit: false)
    #expect(state.pendingText.isEmpty && state.liveTranscript == "星期二开会 Meeting")
    state.confirmCaption(id: clip)
    state.confirmCaption(id: clip)
    #expect(state.pendingText.map(\.text) == ["星期二开会 Meeting"])
    #expect(!state.transcribing && state.liveTranscript.isEmpty && state.dictationID == nil)
}

@MainActor
@Test func cancelledCaptionCannotReviveOrReplaceAnotherRecording() async throws {
    let state = dictationState()
    state.recognizeMandarin = { _ in "旧稿" }
    state.startListening()
    let old = try #require(state.dictationID)
    state.mic.onChunk?(Data([1, 2]))
    state.stopListening()
    let first = state.recognition
    for _ in 0..<1_000 {
        if state.transcriptIsFinal || state.dictationID == nil { break }
        await Task.yield()
    }
    #expect(state.transcriptIsFinal && state.pendingText.isEmpty)
    state.cancelDictation()
    state.startListening()
    let current = try #require(state.dictationID)
    state.receivePreview(id: current, stable: "", tentative: "本次")
    state.receivePreview(id: old, stable: "旧稿", tentative: "过期")
    state.confirmCaption(id: old)
    await first?.value
    #expect(state.liveTranscript == "本次" && state.pendingText.isEmpty)
    state.expireDictation(current)
    #expect(state.speechCaption == nil && state.dictationID == nil)
}

@MainActor
@Test func similarNamesAndConsentChangesCannotBypassCaptionReview() async throws {
    let state = dictationState()
    state.speechVocabulary = "群聊：周末骑行群"
    state.recognizeMandarin = { _ in "给周末奇行群发消息说明天见" }
    state.startListening()
    let id = try #require(state.dictationID)
    state.mic.onChunk?(Data([1, 2]))
    state.stopListening()
    await state.recognition?.value
    #expect(state.speechCaption?.requiresReview == true && !state.hasDraft)
    state.consent = Disclosure.Consent()
    state.confirmCaption(id: id)
    #expect(state.speechCaption == nil && !state.hasDraft && state.pendingText.isEmpty)
}
