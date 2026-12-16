import AVFoundation
import Foundation
import FreefallCore
#if canImport(Speech)
import Speech
#endif

/// A single push-to-talk clip. The audio callback and the UI release event
/// may arrive on different threads. Closing consumes the samples exactly once.
public final class VoiceClip: Sendable {
    private let storage = NSLock()
    private nonisolated(unsafe) var bytes: Data? = Data()
    public static let maximumSeconds = 120

    public init() {}

    public func append(_ chunk: Data) {
        storage.withLock {
            guard let count = bytes?.count else { return }
            if count + chunk.count > Self.maximumSeconds * 48_000 {
                bytes = nil // Never execute a truncated utterance.
            } else {
                bytes?.append(chunk)
            }
        }
    }

    public func finish() -> Data? {
        storage.withLock {
            defer { bytes = nil }
            return bytes
        }
    }
}

/// Uses only installed assets. No audio file, permission change, model
/// download or fallback to a cloud recognizer.
public enum MandarinSpeech {
    public enum Failure: Error {
        case unavailable, empty, conversion

        public var message: String {
            switch self {
            case .unavailable: return tr("本机普通话识别不可用，请检查系统听写语言。", "Mandarin is unavailable. Check your Mac’s dictation languages.")
            case .empty: return tr("没有听清，请按住说话键再试一次。", "No speech heard. Hold the talk keys and try again.")
            case .conversion: return tr("无法读取录音，请检查麦克风。", "Unable to read audio. Check your microphone.")
            }
        }
    }

    public static var supported: Bool {
        #if compiler(>=6.2) && canImport(Speech)
        if #available(macOS 26.0, *) { return SpeechTranscriber.isAvailable }
        #endif
        return false
    }

    public static func transcribe(_ pcm: Data, vocabulary: [String] = []) async throws -> String {
        guard !pcm.isEmpty else { throw Failure.empty }
        guard pcm.count.isMultiple(of: 2), pcm.count <= VoiceClip.maximumSeconds * 48_000 else { throw Failure.conversion }
        #if compiler(>=6.2) && canImport(Speech)
        if #available(macOS 26.0, *), supported { return try await recognize(pcm, vocabulary: vocabulary) }
        #endif
        throw Failure.unavailable
    }

    #if compiler(>=6.2) && canImport(Speech)
    @available(macOS 26.0, *)
    private static func recognize(_ pcm: Data, vocabulary: [String]) async throws -> String {
        guard let locale = await SpeechTranscriber.installedLocales.first(where: {
            $0.language.languageCode?.identifier == "zh" && $0.region?.identifier == "CN"
        }) else { throw Failure.unavailable }
        let module = SpeechTranscriber(locale: locale, preset: .transcription)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw Failure.unavailable
        }
        let buffer = try convert(pcm, to: format)
        try Task.checkCancellation()
        let analyzer = SpeechAnalyzer(modules: [module])
        let context = AnalysisContext()
        context.contextualStrings[.general] = ["备忘录", "微信", "微信群", "Word 文档", "公众号", "联系人"] + Array(vocabulary.prefix(80))
        // Context is optional on older recognizers. Never fall back to cloud audio.
        try? await analyzer.setContext(context)
        let input = AsyncStream<AnalyzerInput> { continuation in
            continuation.yield(AnalyzerInput(buffer: buffer))
            continuation.finish()
        }
        return try await withTaskCancellationHandler {
            let reader = Task { () throws -> String in
                var words = ""
                for try await result in module.results where result.isFinal {
                    words += String(result.text.characters)
                }
                return words.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            do {
                if let end = try await analyzer.analyzeSequence(input) {
                    try await analyzer.finalizeAndFinish(through: end)
                } else {
                    throw Failure.empty
                }
                let text = try await reader.value
                try Task.checkCancellation()
                guard text.rangeOfCharacter(from: .alphanumerics) != nil else { throw Failure.empty }
                return text
            } catch {
                reader.cancel()
                await analyzer.cancelAndFinishNow()
                throw error
            }
        } onCancel: {
            Task { await analyzer.cancelAndFinishNow() }
        }
    }
    #endif

    static func convert(_ pcm: Data, to output: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let format = PCMConverter.outputFormat
        let frames = AVAudioFrameCount(pcm.count / 2)
        guard let source = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let samples = source.int16ChannelData?[0] else { throw Failure.conversion }
        source.frameLength = frames
        pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: pcm.count))
        if output == format { return source }
        let capacity = AVAudioFrameCount(ceil(Double(frames) * output.sampleRate / format.sampleRate)) + 64
        guard let converter = AVAudioConverter(from: format, to: output),
              let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { throw Failure.conversion }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: result, error: &error) { _, flag in
            if fed { flag.pointee = .endOfStream; return nil }
            fed = true
            flag.pointee = .haveData
            return source
        }
        guard status != .error, error == nil, result.frameLength > 0 else { throw Failure.conversion }
        return result
    }
}
