import Foundation

/// A single push-to-talk clip. The audio callback and the UI release event
/// may arrive on different threads. Closing consumes the samples exactly once.
public final class VoiceClip: Sendable {
    private let storage = NSLock()
    private nonisolated(unsafe) var bytes: Data? = Data()
    public static let maximumSeconds = 120

    public let chunks: AsyncStream<Data>?
    private let producer: AsyncStream<Data>.Continuation?

    public init(streaming: Bool = false) {
        if streaming {
            let pair = AsyncStream<Data>.makeStream()
            chunks = pair.stream
            producer = pair.continuation
        } else {
            chunks = nil
            producer = nil
        }
    }

    public func append(_ chunk: Data) {
        storage.withLock {
            guard let count = bytes?.count else { return }
            guard !chunk.isEmpty else { return }
            if chunk.count > Self.maximumSeconds * 48_000 - count {
                producer?.finish()
                bytes = nil // Never execute a truncated utterance.
            } else {
                bytes?.append(chunk)
                producer?.yield(chunk)
            }
        }
    }

    public func finish() -> Data? {
        storage.withLock {
            defer { bytes = nil; producer?.finish() }
            return bytes
        }
    }
}
