import AVFoundation
import Foundation
import Testing
@testable import FreefallClient

@Test func voiceClipRejectsLateChunksAndOversizeRequests() {
    let clip = VoiceClip()
    clip.append(Data([1, 2]))
    clip.append(Data([3, 4]))
    #expect(clip.finish() == Data([1, 2, 3, 4]))
    clip.append(Data([5, 6]))
    #expect(clip.finish() == nil)
    let large = VoiceClip()
    large.append(Data(count: VoiceClip.maximumSeconds * 48_000 + 2))
    #expect(large.finish() == nil)
}

@Test func mandarinRejectsEmptyAndMisalignedAudio() async {
    await #expect(throws: MandarinSpeech.Failure.empty) { try await MandarinSpeech.transcribe(Data()) }
    await #expect(throws: MandarinSpeech.Failure.conversion) { try await MandarinSpeech.transcribe(Data([0])) }
}

/// Opt-in audio fixture, synthesized to a file with the built-in Chinese voice.
/// No microphone, app launch, network or model request.
@Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDIVING_MANDARIN_FIXTURE"] != nil))
func mandarinRecognizesSyntheticSpeech() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["SKYDIVING_MANDARIN_FIXTURE"])
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let audio = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
    try file.read(into: audio)
    let mic = MicStreamer()
    let clip = VoiceClip()
    mic.onChunk = clip.append
    mic.handle(audio)
    let bytes = try #require(clip.finish())
    let text = try await MandarinSpeech.transcribe(bytes)
    #expect(text.contains("明天") && text.contains("开会"))
}
