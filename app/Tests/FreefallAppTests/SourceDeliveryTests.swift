import Foundation
import Testing
import FreefallCore
@testable import FreefallApp

@Suite @MainActor struct SourceDeliveryTests {
    let request = "查一下新馆是哪年开放的，整理成 Word 文档保存到下载文件夹，注明来源"

    @Test func directOnlyWithoutChangingTheSearchOrDraftUI() {
        for replay in [true, false] {
            let s = onboardingState()
            s.status = .connecting
            s.provider = "OpenAI"
            s.captureMode = .screen
            s.mode = .background
            s.tasks = []
            s.ask(request, replay: replay)
            #expect((s.pendingText.first?.source != nil) == !replay)
            #expect(s.pendingText.first?.text == request)
            #expect(s.searchBoard == nil && !s.hasDraft)
        }
    }

    @Test func cancelAndNoOverwriteUseOnlyATemporaryFolder() throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        for sample in [request, request.replacingOccurrences(of: "Word 文档", with: "TXT 文件")] {
            let doc = try #require(SourceDocument.parse(sample))
            let text = "答案　2009\n\n来源　https://www.unesco.org/"
            #expect(throws: (any Error).self) {
                _ = try NativeDocument.saveSource(doc, body: text, directory: folder) { throw NativeDocument.Problem.changed }
            }
            #expect(!manager.fileExists(atPath: folder.appendingPathComponent(doc.filename).path))
            let url = try NativeDocument.saveSource(doc, body: text, directory: folder) {}
            let original = try Data(contentsOf: url)
            #expect(doc.plain ? original == Data(text.utf8) : original.starts(with: [80, 75]))
            #expect(throws: (any Error).self) {
                _ = try NativeDocument.saveSource(doc, body: "other", directory: folder) {}
            }
            let after = try Data(contentsOf: url)
            #expect(original == after)
        }
    }

    @Test func latePublishedListCannotPromoteAnUnverifiedSave() {
        var records: [TaskRecord] = []
        let t = TaskUpdated(taskID: "1", state: "done", title: request)
        TaskBook.update(t, session: "fixture", mode: "drive", in: &records)
        records[0].state = "stopped"
        records[0].localFileReceipt = false
        TaskBook.update(t, session: "fixture", mode: "drive", in: &records)
        #expect(!records[0].landed)
    }
}
