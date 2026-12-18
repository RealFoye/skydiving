import Foundation
import Testing
@testable import FreefallCore

@Test func captionRequiresReleaseAndOneMatchingTerminalResult() {
    let id = UUID()
    var c = SpeechCaption(id: id)
    c.update(id: id, stable: "明天", tentative: "开")
    c.update(id: id, stable: "明天", tentative: "开会")
    c.update(id: UUID(), stable: "", tentative: "过期")
    #expect(c.text == "明天开会")
    let early = c.finish(id: id, text: "early", review: false)
    #expect(!early && c.result(for: id, explicit: true) == nil)
    c.release()
    c.update(id: id, stable: "late", tentative: "")
    #expect(c.text == "明天开会")
    let wrong = c.finish(id: UUID(), text: "wrong", review: false)
    let ok = c.finish(id: id, text: "明天开会 3pm", review: false)
    let duplicate = c.finish(id: id, text: "duplicate", review: false)
    #expect(!wrong && ok && !duplicate)
    #expect(c.result(for: id, explicit: false) == "明天开会 3pm")
    c.edit()
    let long = String(repeating: "中文🌱 English ", count: 120) + "结束"
    c.replace(long)
    #expect(c.result(for: id, explicit: false) == nil)
    #expect(c.result(for: UUID(), explicit: true) == nil)
    #expect(c.result(for: id, explicit: true) == long)
}

@Test func captionStaysOnTheSameScreenAndPrefersTheLowerEdge() {
    let work = CGRect(x: -1280, y: 25, width: 1280, height: 695)
    let size = CGSize(width: 304, height: 106)
    for bar in [CGRect(x: -500, y: 270, width: 304, height: 58),
                CGRect(x: -1400, y: 36, width: 304, height: 58),
                CGRect(x: -120, y: 32, width: 304, height: 58)] {
        let p = SpeechCaption.origin(bar: bar, size: size, work: work)
        let frame = CGRect(origin: p, size: size)
        #expect(work.contains(frame) && !bar.intersects(frame))
        if bar.minY > 200 { #expect(frame.maxY == bar.minY - 6) }
    }
}
