import AVFoundation
import Foundation
import FreefallClient
import FreefallCore

extension AppState {
    enum TalkTrigger { case shortcut, button }

    var recordingHint: String {
        talkTrigger == .button
            ? tr("正在听 · 再点麦克风结束", "Listening · Click mic again to finish")
            : tr("正在听 · 松开后核对", "Listening · Release to review")
    }

    /// Hotkey down or the first microphone click. A clip's route is fixed
    /// here; a preference change cannot send locally buffered PCM to a server.
    func startListening(from trigger: TalkTrigger = .shortcut) {
        guard question == nil else { questionChanged?(); return }
        session?.stopSpeaking()
        guard searchBoard == nil, laneBoard == nil, !writeLocked, !localBusy, !recordingShortcut, !listening, !transcribing, !live else { return }
        let id = UUID()
        let correcting = activeDesktopTask || pendingCorrection != nil || !pendingText.isEmpty
        guard correcting || overlay.model.confirm == nil else { return }
        // Stop on key-down, before permissions, connection checks or audio.
        if correcting { beginCorrection(clip: id) }
        defer {
            if correcting && dictationID != id {
                session?.cancelSteering()
                dictationIsCorrection = false
            }
        }
        guard disclosureAccepted else { needsDisclosure = true; showDisclosure(); return }
        guard micPermission() == .authorized else {
            if micPermission() == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] allowed in
                    DispatchQueue.main.async {
                        self?.voiceFeedback = allowed
                            ? tr("麦克风已开启，请重新按住说话键。", "Microphone allowed. Hold the talk keys again.")
                            : tr("请在系统设置中允许使用麦克风。", "Allow the microphone in System Settings.")
                    }
                }
            } else {
                voiceError(tr("请在系统设置中允许 Skydiving 使用麦克风。", "Allow microphone access for Skydiving in System Settings."))
            }
            return
        }
        if !macMandarin && (session == nil || status != .connected) {
            if status != .connecting { connect() }
            voiceError(tr("模型服务还没连接，请连接后再按住说话。", "Wait for a connection, then hold the talk keys again."))
            return
        }
        // Older services run a task on audio.end, before the user can cancel.
        guard macMandarin || session?.reviewsDictation == true else {
            voiceError(tr("当前服务无法预览听写，请改用本机普通话或键盘。", "This service cannot preview dictation. Use local Mandarin or type instead."))
            return
        }
        dictationIsCorrection = correcting
        if !correcting { session?.resumeInput() }
        dictationID = id
        speechCaption = SpeechCaption(id: id)
        captionPointer = nil
        dictationPointer = nil
        talkTrigger = trigger
        speechRetry = false
        recognitionElapsedMS = nil
        floatingNotice = nil
        voiceFeedback = nil
        localFeedback = nil
        mic.onLevel = { [weak self] level in
            DispatchQueue.main.async {
                guard self?.dictationID == id, self?.listening == true else { return }
                self?.overlay.model.setMicLevel(level)
            }
        }
        if macMandarin {
            let clip = VoiceClip(streaming: recognizeMandarin == nil && MandarinSpeech.supported)
            if let chunks = clip.chunks {
                let names = vocabulary
                // Previews arrive off the main thread. Only the main queue
                // reads the weak reference, so the box may cross threads.
                let owner = MainQueueOwner(self)
                streamedSpeech = Task {
                    try await MandarinSpeech.transcribe(chunks, vocabulary: names) { stable, tentative in
                        DispatchQueue.main.async {
                            owner.state?.receivePreview(id: id, stable: stable, tentative: tentative)
                        }
                    }
                }
            }
            activeClip = clip
            mic.onChunk = clip.append
        } else {
            // Keep the stream tied to its original session.
            mic.onChunk = { [weak self, weak session] chunk in
                guard let self, let session, self.dictationID == id, self.session === session else { return }
                self.audioSeq &+= 1
                session.sendAudio(chunk, seq: self.audioSeq)
            }
        }
        mic.deviceID = chosenMicrophone
        do {
            if let startMicrophone { try startMicrophone() } else { try mic.start() }
            listening = true
            if !correcting { session?.warmCaptureForDictation() }
            overlay.model.onStop = { [weak self] in self?.stop() }
            overlay.model.set(state: .listening, text: recordingHint)
            scheduleSpeechTimeout(id: id, seconds: VoiceClip.maximumSeconds)
        } catch {
            cancelDictation()
            voiceError(tr("无法开始录音，请检查麦克风。", "Unable to record. Check your microphone."))
        }
    }

    /// Release or the second click. Only an explicit release may submit speech.
    func stopListening(from trigger: TalkTrigger = .shortcut) {
        // A stray key-up must never submit a recording started by a click.
        guard listening, !live, trigger == talkTrigger || trigger == .button, let id = dictationID else { return }
        guard overlay.model.confirm == nil else { cancelDictation(); return }
        closeMicrophone()
        speechCaption?.release()
        speechTimeout?.cancel()
        guard let clip = activeClip else {
            if let session, session.reviewsDictation {
                transcribing = true
                recognitionStarted = .now
                dictationPointer = session.endAudio(dictationID: id)
                scheduleSpeechTimeout(id: id, seconds: 40)
            } else {
                cancelDictation()
                voiceError(tr("服务连接已改变，录音已丢弃。", "Connection changed. Recording discarded."))
                return
            }
            overlay.model.set(state: .thinking)
            return
        }
        activeClip = nil
        guard let audio = clip.finish(), !audio.isEmpty else {
            cancelDictation()
            voiceError(MandarinSpeech.Failure.empty.message)
            return
        }
        recognitionStarted = .now
        transcribing = true
        overlay.model.set(state: .thinking, text: tr("正在识别普通话", "Transcribing Mandarin"))
        scheduleSpeechTimeout(id: id, seconds: 20)
        let names = vocabulary
        let recognize = recognizeMandarin ?? { try await MandarinSpeech.transcribe($0, vocabulary: names) }
        let stream = streamedSpeech
        recognition = Task { @MainActor [weak self] in
            let result: Result<String, Error>
            do {
                if let stream { result = .success(try await stream.value) }
                else { result = .success(try await recognize(audio)) }
            } catch { result = .failure(error) }
            guard !Task.isCancelled, let self, self.dictationID == id else { return }
            self.streamedSpeech = nil
            self.speechTimeout?.cancel()
            self.recognitionElapsedMS = self.recognitionStarted.map(Self.elapsedMS)
            switch result {
            case .success(let words):
                await self.offerTranscript(words, id: id)
            case .failure(let error):
                self.cancelDictation()
                self.voiceError((error as? MandarinSpeech.Failure)?.message ??
                    tr("本机识别失败，请检查普通话听写资源。", "Local recognition failed. Check Mandarin dictation resources."))
            }
        }
    }

    func receivePreview(id: UUID, stable: String, tentative: String) {
        guard dictationID == id, listening, !live, overlay.model.confirm == nil else { return }
        speechCaption?.update(id: id, stable: stable, tentative: tentative)
    }

    /// An ordinary Live transcript, a partial result, an old session or a
    /// duplicate reply may never enter the local action router.
    func receiveDictation(_ result: LiveTranscript) {
        guard result.role == "user", result.final == true, let clip = result.dictation_id,
              let id = dictationID, id.uuidString == clip, let point = dictationPointer,
              transcribing, !listening, !macMandarin, !live else { return }
        if result.stopped == true {
            cancelDictation(notify: false)
            discardCorrection()
            overlay.model.set(state: .paused, text: tr("已停止", "Stopped"))
            return
        }
        dictationPointer = nil // consume the server response exactly once
        speechTimeout?.cancel()
        recognitionElapsedMS = recognitionStarted.map(Self.elapsedMS)
        recognition = Task { @MainActor [weak self] in
            await self?.offerTranscript(result.text, id: id, pointer: point)
        }
    }

    func finishRemoteDictation(_ clip: String) -> Bool {
        guard transcribing, !listening, !macMandarin, !live, dictationPointer != nil,
              clip == dictationID?.uuidString else { return false }
        recognitionElapsedMS = recognitionStarted.map(Self.elapsedMS)
        cancelDictation(notify: false)
        return true
    }

    @MainActor
    func offerTranscript(_ words: String, id: UUID, pointer: ClientState.Point? = nil) async {
        guard !Task.isCancelled, dictationID == id, transcribing, !listening else { return }
        guard overlay.model.confirm == nil, disclosureAccepted, !live, !writeLocked, !localBusy else {
            cancelDictation(notify: false)
            return
        }
        let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = text.trimmingCharacters(in: .punctuationCharacters).lowercased()
        guard key.rangeOfCharacter(from: .alphanumerics) != nil else {
            cancelDictation(notify: false)
            voiceError(MandarinSpeech.Failure.empty.message)
            return
        }
        if Self.stopWords.contains(key) {
            stop()
            overlay.model.set(state: .paused, text: tr("已停止", "Stopped"))
            return
        }
        let ambiguous = !wantsGuidance(text) && (RequestRouting.localChat(text).map {
            !RecipientHint.matches($0, in: savedNames).isEmpty
        } ?? false)
        let review = dictationIsCorrection || reviewSpeech || ambiguous
        captionPointer = pointer
        guard speechCaption?.finish(id: id, text: text, review: review) == true else {
            cancelDictation(notify: false)
            return
        }
        overlay.model.set(state: .paused, text: review ? tr("请核对语音", "Review dictation") : tr("即将发送", "Sending"))
        if review {
            scheduleSpeechTimeout(id: id, seconds: VoiceClip.maximumSeconds)
            return
        }
        do { try await Task.sleep(for: .milliseconds(autoSendDelayMS)) } catch { return }
        guard !Task.isCancelled else { return }
        confirmCaption(id: id, explicit: false)
    }

    func editCaption(id: UUID) {
        guard dictationID == id, transcriptIsFinal else { return }
        speechCaption?.edit()
        scheduleSpeechTimeout(id: id, seconds: VoiceClip.maximumSeconds)
    }

    func confirmCaption(id: UUID, explicit: Bool = true) {
        guard dictationID == id, let text = speechCaption?.result(for: id, explicit: explicit) else { return }
        guard transcribing, !listening, !live, !localBusy, !writeLocked, disclosureAccepted,
              overlay.model.confirm == nil else {
            cancelDictation(notify: false)
            return
        }
        let point = captionPointer
        captionPointer = nil
        dictationID = nil
        speechCaption = nil
        speechTimeout?.cancel()
        recognition = nil
        transcribing = false
        session?.endDictationCaptureWarm()
        submitTranscript(text, pointer: point)
    }

    static let stopWords: Set<String> = ["停", "停下", "停止", "别动", "取消", "停止操作", "stop", "cancel"]

    func submitTranscript(_ words: String, pointer: ClientState.Point? = nil) {
        let interrupted = dictationIsCorrection
        dictationIsCorrection = false
        let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = text.trimmingCharacters(in: .punctuationCharacters).lowercased()
        guard key.rangeOfCharacter(from: .alphanumerics) != nil else {
            voiceError(MandarinSpeech.Failure.empty.message)
            return
        }
        if Self.stopWords.contains(key) {
            stop()
            overlay.model.set(state: .paused, text: tr("已停止", "Stopped"))
            return
        }
        guard overlay.model.confirm == nil else {
            voiceFeedback = tr("有操作等待确认，未发送这次语音。", "Approval pending. Your request was discarded.")
            return
        }
        guard disclosureAccepted, !live else {
            voiceError(tr("共享设置已变更，未发送这次语音。", "Sharing changed. Your request was discarded."))
            return
        }
        if interrupted {
            holdCorrection(text, alreadyStopped: true)
            return
        }
        voiceFeedback = tr("识别结果 · ", "Heard · ") + text
        overlay.model.transcript(text)
        overlay.model.set(state: .thinking)
        // The same consent checks, queue and safety policy as keyboard input.
        ask(text, preserveDraft: true, pointer: pointer)
    }

    private func closeMicrophone() {
        if listening {
            if let stopMicrophone { stopMicrophone() } else { mic.stop() }
        }
        mic.onChunk = nil
        mic.onLevel = nil
        listening = false
        overlay.model.setMicLevel(0)
    }

    /// Escape, Stop, reconfiguration, or a lost key-up. Never endAudio()
    /// on cancellation: that would turn a partial recording into a command.
    func cancelDictation(notify: Bool = true) {
        guard dictationID != nil else { return }
        if dictationIsCorrection { session?.cancelSteering() }
        dictationIsCorrection = false
        let streaming = (listening && activeClip == nil) || dictationPointer != nil
        dictationPointer = nil
        dictationID = nil
        captionPointer = nil
        speechCaption = nil
        speechTimeout?.cancel()
        streamedSpeech?.cancel()
        streamedSpeech = nil
        _ = activeClip?.finish()
        recognition?.cancel()
        recognition = nil
        transcribing = false
        closeMicrophone()
        activeClip = nil
        session?.endDictationCaptureWarm()
        if streaming && notify { session?.userStop() } // discards the server's buffer
        if overlay.model.confirm == nil { overlay.model.set(state: .idle) }
    }

    private func scheduleSpeechTimeout(id: UUID, seconds: Int) {
        speechTimeout?.cancel()
        speechTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.expireDictation(id)
        }
    }

    func expireDictation(_ id: UUID) {
        guard id == dictationID else { return }
        let recording = listening
        let reviewing = transcriptIsFinal
        let remote = dictationPointer != nil
        cancelDictation()
        if reviewing {
            voiceError(tr("核对超时，未发送语音。", "Review timed out. Nothing was sent."))
            return
        }
        if remote {
            voiceError(tr("语音识别超时，已取消。请重试。", "Speech recognition timed out. Please try again."))
            return
        }
        voiceError(recording ? tr("录音超时，已取消。请按住说话，说完松开。", "Recording timed out. Hold to talk, then release.")
                             : tr("本机识别超时，已取消。", "Local transcription timed out."))
    }

    func voiceError(_ message: String) {
        speechRetry = true
        if hasDraft { localFeedback = message }
        voiceFeedback = message
        if overlay.model.confirm == nil { overlay.model.showError(message) }
    }

    static func audioError(_ message: String) -> String {
        if message == "No audio: hold the talk keys" {
            return tr("没有录到声音，请按住说话键，讲完再松开。", message)
        }
        if message == "Still transcribing, try again" {
            return tr("上一次语音还在识别，请稍后再试。", message)
        }
        if message == "No speech heard" { return MandarinSpeech.Failure.empty.message }
        if message.hasPrefix("Voice needs an API key") {
            return tr("云端识别需要密钥，可在“说话与朗读”切换为本机普通话。", message)
        }
        if message == "Cannot transcribe or start task" {
            return tr("无法识别语音或启动任务。", message)
        }
        return message
    }
}

/// A weak reference to the app state that is only read on the main queue.
private final class MainQueueOwner: @unchecked Sendable {
    weak var state: AppState?
    init(_ state: AppState) { self.state = state }
}
