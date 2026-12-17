import Foundation
import Testing
import FreefallCore
@testable import FreefallApp

@Suite struct AlphaReleaseTests {
    @MainActor @Test func isolatedLocalWorkflowsWriteNewFilesOnly() throws {
        #expect(MemoryStore.defaultDirectory.lastPathComponent == ".skydiving")
        #expect(Disclosure.memorySent.contains("~/.skydiving"))
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let checks = try LocalWorkflowCheck.run(in: folder)
        #expect(checks == ["word_docx", "notes_png", "wechat_draft", "text_utf8", "draft_guard", "interrupt_review"])
        #expect(try fm.contentsOfDirectory(atPath: folder.path).sorted() == ["meeting.docx", "meeting.txt", "pig.png"])
        let original = try Data(contentsOf: folder.appendingPathComponent("meeting.docx"))
        #expect(throws: Error.self) { try LocalWorkflowCheck.run(in: folder) }
        #expect(try Data(contentsOf: folder.appendingPathComponent("meeting.docx")) == original)
    }
}
