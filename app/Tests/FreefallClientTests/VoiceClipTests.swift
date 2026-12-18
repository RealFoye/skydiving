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

@Test func streamingClipFlushesOnceAndRejectsCallbacksAfterRelease() async throws {
    let clip = VoiceClip(streaming: true)
    let chunks = try #require(clip.chunks)
    clip.append(Data([1, 2]))
    clip.append(Data([3, 4]))
    let recorded = try #require(clip.finish())
    clip.append(Data([5, 6]))
    var collected = Data()
    for await packet in chunks { collected.append(packet) }
    #expect(collected == recorded && collected == Data([1, 2, 3, 4]))
    #expect(clip.finish() == nil)
}
