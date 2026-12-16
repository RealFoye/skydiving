import AVFoundation
import Foundation
import Testing
@testable import FreefallClient

/// Spoken replies: the on-device voice renders real audio for a `say` line.
/// Rendered to buffers with AVSpeechSynthesizer.write, never played.
/// FREEFALL_REPLY_WAV=<path> also writes the audio to a WAV there, so a
/// speech-to-text check can compare it with the reply text (README: Voice that stays on your Mac).
@Suite struct SpokenReplyTests {
    static let reply = "I typed hello"

    /// Some macOS voices end with a one-frame buffer followed by didFinish,
    /// others send an empty buffer. Only the first completion resumes the test.
    private final class Render: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
        typealias Output = (frames: Int, rate: Double, peak: Float)
        let lock = NSLock()
        let path: String?
        var done: CheckedContinuation<Output?, Never>?
        var audio: Output = (0, 0, 0)
        var file: AVAudioFile?

        init(path: String?, done: CheckedContinuation<Output?, Never>) {
            self.path = path
            self.done = done
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
            finish()
        }

        func finish(timeout: Bool = false) {
            lock.withLock {
                file = nil
                done?.resume(returning: timeout ? nil : audio)
                done = nil
            }
        }

        func append(_ buffer: AVAudioBuffer) {
            guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else { finish(); return }
            lock.withLock {
                guard done != nil else { return }
                audio.frames += Int(pcm.frameLength)
                audio.rate = pcm.format.sampleRate
                if let ch = pcm.floatChannelData?[0] {
                    for i in 0..<Int(pcm.frameLength) { audio.peak = max(audio.peak, abs(ch[i])) }
                } else if let ch = pcm.int16ChannelData?[0] {
                    for i in 0..<Int(pcm.frameLength) { audio.peak = max(audio.peak, abs(Float(ch[i]) / 32768)) }
                }
                if let path {
                    if file == nil {
                        file = try? AVAudioFile(forWriting: URL(fileURLWithPath: path), settings: pcm.format.settings,
                                                commonFormat: pcm.format.commonFormat, interleaved: pcm.format.isInterleaved)
                    }
                    try? file?.write(from: pcm)
                }
            }
        }
    }

    private static func render(_ u: AVSpeechUtterance, to path: String?) async -> Render.Output? {
        let synth = AVSpeechSynthesizer()
        defer { withExtendedLifetime(synth) {} }
        return await withCheckedContinuation { done in
            let render = Render(path: path, done: done)
            synth.delegate = render
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) { render.finish(timeout: true) }
            synth.write(u) { render.append($0) }
        }
    }

    @Test func onDeviceVoiceRendersTheReply() async throws {
        let speech = SystemSpeech()
        #expect(speech.utterance("   ") == nil)  // a blank line is never spoken
        let u = try #require(speech.utterance("  \(Self.reply)\n"))
        #expect(u.speechString == Self.reply)
        let out = ProcessInfo.processInfo.environment["FREEFALL_REPLY_WAV"]
        let output = await Self.render(u, to: out)
        let r = try #require(output, "Speech synthesis did not finish within 15 seconds")
        #expect(r.rate > 0)
        let seconds = Double(r.frames) / r.rate
        // Three words at normal speed: well under a second is silence or a
        // stub, several seconds a stuck voice.
        #expect(seconds > 0.4 && seconds < 5, "rendered \(seconds) s")
        #expect(r.peak > 0.05, "peak \(r.peak): the audio is not silent")
    }
}
