import AppKit
import FreefallClient
import FreefallCore

/// Exercise the real local routing and writers with fixed public samples.
/// No consent is granted, and no action in another app is requested.
enum LocalWorkflowCheck {
    enum Failure: Error { case setup, word, picture, group, unexpectedAction }

    @MainActor static func run(in output: URL) throws -> [String] {
        let id = "dev.realfoye.skydiving.check." + UUID().uuidString
        guard let store = UserDefaults(suiteName: id) else { throw Failure.setup }
        defer { store.removePersistentDomain(forName: id) }
        let state = AppState(store: store, memory: MemoryStore(directory: output.appendingPathComponent("memory")))
        state.keyIsSaved = { _ in false }
        state.brainKeys = { _ in [:] }
        state.quietSessions = true
        state.provider = "Demo"
        state.mode = .background
        state.status = .connecting // regressions queue text instead of opening a connection
        var expanded = false
        let bar = FloatingBar(state: state, expand: { expanded = true })
        func request(_ text: String) throws {
            state.ask(text)
            guard bar.hasDetails, !expanded, !state.localBusy, state.session == nil,
                  state.pendingText.isEmpty, !state.brain.running else { throw Failure.unexpectedAction }
        }
        try request("新建一个 Word 文档，输入明天上午九点开会")
        guard let doc = state.documentDraft, doc.kind == .newWord, doc.body == "明天上午九点开会" else {
            throw Failure.word
        }
        let word = output.appendingPathComponent("meeting.docx")
        try NativeDocument.writeDocx(doc.body, to: word)
        let readback = try NSAttributedString(data: Data(contentsOf: word),
            options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil)
        guard readback.string.trimmingCharacters(in: .newlines) == doc.body else { throw Failure.word }
        try request("在备忘录里用画笔画小猪")
        guard state.documentDraft?.kind == .notesDrawing else { throw Failure.picture }
        let image = output.appendingPathComponent("pig.png")
        try NativeDocument.picture().write(to: image, options: .withoutOverwriting)
        guard let bitmap = NSBitmapImageRep(data: try Data(contentsOf: image)),
              bitmap.pixelsWide == 1280, bitmap.pixelsHigh == 1040 else { throw Failure.picture }
        try request("微信在周末骑行群里发送一条消息说明天见")
        guard state.documentDraft == nil, state.chatDraft?.valid == true,
              state.chatDraft == ChatDraft(kind: .group, recipient: "周末骑行群", body: "明天见") else {
            throw Failure.group
        }
        state.discardDraft()
        guard !bar.hasDetails else { throw Failure.unexpectedAction }
        return ["word_docx", "notes_png", "wechat_draft"]
    }
}
