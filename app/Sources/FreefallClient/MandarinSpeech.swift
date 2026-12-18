import AVFoundation
import Foundation
import FreefallCore
#if canImport(Speech)
import Speech
#endif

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
        let audio = AsyncStream<Data> { $0.yield(pcm); $0.finish() }
        return try await transcribe(audio, vocabulary: vocabulary) { _, _ in }
    }

    public static func transcribe(_ chunks: AsyncStream<Data>, vocabulary: [String],
                                  preview: @escaping @Sendable (String, String) -> Void) async throws -> String {
        #if compiler(>=6.2) && canImport(Speech)
        if #available(macOS 26.0, *), supported {
            return try await recognize(chunks, vocabulary: vocabulary, preview: preview)
        }
        #endif
        throw Failure.unavailable
    }

    #if compiler(>=6.2) && canImport(Speech)
    @available(macOS 26.0, *)
    private static func recognize(_ chunks: AsyncStream<Data>, vocabulary: [String],
                                  preview: @escaping @Sendable (String, String) -> Void) async throws -> String {
        guard let locale = await SpeechTranscriber.installedLocales.first(where: {
            $0.language.languageCode?.identifier == "zh" && $0.region?.identifier == "CN"
        }) else { throw Failure.unavailable }
        let module = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                       reportingOptions: [.volatileResults], attributeOptions: [])
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw Failure.unavailable
        }
        try Task.checkCancellation()
        let analyzer = SpeechAnalyzer(modules: [module])
        let context = AnalysisContext()
        context.contextualStrings[.general] = ["备忘录", "微信", "微信群", "Word 文档", "公众号", "联系人"] + Array(vocabulary.prefix(80))
        // Context is optional on older recognizers. Never fall back to cloud audio.
        try? await analyzer.setContext(context)
        // Keep conversion off the microphone callback. Coalesce its short
        // packets, but never drop PCM. finish() flushes the last partial batch.
        let (input, sink) = AsyncThrowingStream<AnalyzerInput, Error>.makeStream()
        let feeder = Task {
            var pending = Data()
            var total = 0
            do {
                for await chunk in chunks {
                    try Task.checkCancellation()
                    guard chunk.count <= VoiceClip.maximumSeconds * 48_000 - total else { throw Failure.conversion }
                    total += chunk.count
                    pending.append(chunk)
                    if pending.count >= 9_600 && pending.count.isMultiple(of: 2) {
                        sink.yield(AnalyzerInput(buffer: try convert(pending, to: format)))
                        pending.removeAll(keepingCapacity: true)
                    }
                }
                try Task.checkCancellation()
                guard total > 0, pending.count.isMultiple(of: 2) else { throw Failure.empty }
                if !pending.isEmpty { sink.yield(AnalyzerInput(buffer: try convert(pending, to: format))) }
                sink.finish()
            } catch { sink.finish(throwing: error) }
        }
        defer { feeder.cancel(); sink.finish() }
        return try await withTaskCancellationHandler {
            let reader = Task { () throws -> String in
                var words = ""
                for try await result in module.results {
                    try Task.checkCancellation()
                    let next = String(result.text.characters)
                    if result.isFinal {
                        words += next
                        preview(words, "")
                    } else {
                        preview(words, next)
                    }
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
            feeder.cancel()
            sink.finish(throwing: CancellationError())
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
