import AppKit
import Carbon
import FreefallClient
import FreefallCore
import SwiftUI

/// A real image attachment, not an annotation floating above Notes.
struct PigDrawing: View {
    var body: some View {
        Canvas { c, size in
            let scale = min(size.width / 320, size.height / 260)
            c.translateBy(x: (size.width - 320 * scale) / 2, y: (size.height - 260 * scale) / 2)
            c.scaleBy(x: scale, y: scale)
            let ink = Color(red: 0.33, green: 0.15, blue: 0.18)
            let pink = Color(red: 1, green: 0.74, blue: 0.72)
            let rose = Color(red: 1, green: 0.54, blue: 0.6)
            func line(_ p: Path, _ width: CGFloat = 6) {
                c.stroke(p, with: .color(ink), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
            }
            func oval(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ fill: Color, _ stroke: Bool = false) {
                let p = Path(ellipseIn: CGRect(x: x, y: y, width: w, height: h))
                c.fill(p, with: .color(fill))
                if stroke { line(p) }
            }
            oval(63, 222, 200, 14, ink.opacity(0.11))
            var curl = Path()
            curl.move(to: CGPoint(x: 236, y: 150))
            curl.addCurve(to: CGPoint(x: 278, y: 136), control1: CGPoint(x: 305, y: 201), control2: CGPoint(x: 305, y: 120))
            curl.addCurve(to: CGPoint(x: 307, y: 114), control1: CGPoint(x: 254, y: 156), control2: CGPoint(x: 314, y: 159))
            line(curl, 5)
            for x in [105.0, 189.0] { oval(x, 183, 29, 46, pink, true) }
            oval(76, 83, 188, 131, pink, true)
            for x in [63.0, 163.0] {
                var ear = Path()
                ear.move(to: CGPoint(x: x - 13, y: 99))
                ear.addQuadCurve(to: CGPoint(x: x - 8, y: 26), control: CGPoint(x: x - 38, y: 22))
                ear.addQuadCurve(to: CGPoint(x: x + 42, y: 72), control: CGPoint(x: x + 30, y: 32))
                ear.closeSubpath()
                c.fill(ear, with: .color(rose))
                line(ear)
            }
            oval(30, 52, 188, 147, pink, true)
            oval(67, 131, 22, 12, rose)
            oval(161, 131, 22, 12, rose)
            for x in [79.0, 154.0] { oval(x, 102, 11, 16, ink); oval(x + 2, 104, 4, 5, .white) }
            oval(92, 122, 61, 42, rose, true)
            for x in [107.0, 130.0] { oval(x, 136, 8, 14, ink) }
            var smile = Path()
            smile.move(to: CGPoint(x: 116, y: 174))
            smile.addQuadCurve(to: CGPoint(x: 144, y: 170), control: CGPoint(x: 131, y: 186))
            line(smile, 4)
        }.background(Color(red: 1, green: 0.98, blue: 0.94))
        .accessibilityLabel(tr("粉红小猪插图", "Pink pig illustration"))
    }
}

struct WordTarget: Equatable {
    let windowID: Int
    let name: String
    let fullName: String
    let pid: pid_t
    let review: UUID
}

enum NativeDocument {
    enum Problem: Error { case unreadable, changed, unavailable, automation, uncertain }
    static func docx(_ body: String) throws -> Data {
        let text = NSAttributedString(string: body, attributes: [.font: NSFont.systemFont(ofSize: 14)])
        let data = try text.data(from: NSRange(location: 0, length: text.length),
                                 documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML])
        let back = try NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil)
        guard data.starts(with: [80, 75]), wordMatches(back.string, body: body) else {
            throw Problem.unreadable
        }
        return data
    }

    static func writeDocx(_ body: String, to url: URL) throws {
        try writeVerified(docx(body), to: url)
    }

    static func writeVerified(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .withoutOverwriting)
        guard try Data(contentsOf: url) == data else { throw Problem.uncertain }
    }

    /// New files only. The path comes from a local one-use review, never
    /// from page text or a model. Both TXT and DOCX are read back on disk.
    static func saveNew(body: String, plain: Bool, review: UUID, claim: () throws -> Void) throws -> URL {
        let dir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                              appropriateFor: nil, create: true).appendingPathComponent("Skydiving/Drafts")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("Skydiving-\(review.uuidString)").appendingPathExtension(plain ? "txt" : "docx")
        try claim()
        if plain { try writeVerified(Data(body.utf8), to: url) }
        else { try writeDocx(body, to: url) }
        return url
    }

    /// No user-supplied path or model-selected filename. Build and check the
    /// package before the last cancellation/target check, then create once.
    static func saveSource(_ document: SourceDocument, body: String, directory: URL,
                           claim: () throws -> Void) throws -> URL {
        let attributes = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard directory.isFileURL, attributes.isDirectory == true, attributes.isSymbolicLink == false,
              !body.isEmpty else { throw Problem.unavailable }
        let url = directory.appendingPathComponent(document.filename)
        let data = document.plain ? Data(body.utf8) : try docx(body)
        try claim()
        try writeVerified(data, to: url)
        return url
    }

    @MainActor static func picture() throws -> Data {
        let r = ImageRenderer(content: PigDrawing().frame(width: 640, height: 520))
        r.scale = 2
        guard let image = r.cgImage, let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw Problem.unreadable
        }
        return data
    }

    // All automation programs are constant. Text and names travel as data.
    static let textApp = "com.apple.TextEdit"
    static let wordApp = "com.microsoft.Word"
    static let notesApp = "com.apple.Notes"
    static let inspectWord = """
    on applydraft()
        with timeout of 8 seconds
        tell application id "com.microsoft.Word"
            if (count of documents) is 0 then return "missing"
            set targetWindow to active window
            set targetID to id of targetWindow
            set targetDoc to document of targetWindow
            set original to content of text object of targetDoc
            if original is not "" and original is not (ASCII character 13) then return "changed"
            if (count of tables of targetDoc) > 0 or (count of inline shapes of targetDoc) > 0 or (count of shapes of targetDoc) > 0 then return "changed"
            set docName to name of targetDoc
            set docPath to full name of targetDoc
            if (id of active window) is not targetID then return "changed"
            return {targetID, docName, docPath}
        end tell
        end timeout
    end applydraft
    """
    static let word = """
    on applydraft(plainText, bringForward, expectedID, expectedName, expectedPath)
        with timeout of 8 seconds
        tell application id "com.microsoft.Word"
            if (count of documents) is 0 then return "missing"
            if (id of active window) is not expectedID then return "changed"
            set targetDoc to document of window id expectedID
            if (name of targetDoc) is not expectedName or (full name of targetDoc) is not expectedPath then return "changed"
            set original to content of text object of targetDoc
            if original is not "" and original is not (ASCII character 13) then return "changed"
            if (count of tables of targetDoc) > 0 or (count of inline shapes of targetDoc) > 0 or (count of shapes of targetDoc) > 0 then return "changed"
            if (content of text object of targetDoc) is not original then return "changed"
            if (id of active window) is not expectedID then return "changed"
            set content of text object of targetDoc to plainText
            if (id of active window) is not expectedID then return "uncertain"
            set readback to content of text object of targetDoc
            if bringForward then activate
            return {"written", readback}
        end tell
        end timeout
    end applydraft
    """
    static let notes = """
    on applydraft(filePath, bringForward)
        set pngFile to (POSIX file filePath) as alias
        with timeout of 8 seconds
        tell application id "com.apple.Notes"
            set dest to default folder of default account
            set newNote to make new note at dest with properties {body:"<h1>小猪</h1>"}
            set noteID to id of newNote
            set artwork to make new attachment at newNote with data pngFile
            set artworkID to id of artwork
            if (count of attachments of newNote) is not 1 then return "uncertain"
            if (id of attachment 1 of newNote) is not artworkID then return "uncertain"
            if (id of newNote) is not noteID then return "uncertain"
            if bringForward then
                show newNote
                activate
            end if
            return "ok"
        end tell
        end timeout
    end applydraft
    """

    static func execute(_ source: String, _ parameters: [NSAppleEventDescriptor]) throws -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kASAppleScriptSuite),
            eventID: AEEventID(kASSubroutineEvent), targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: "applydraft"), forKeyword: AEKeyword(keyASSubroutineName))
        let args = NSAppleEventDescriptor.list()
        for (index, value) in parameters.enumerated() { args.insert(value, at: index + 1) }
        event.setParam(args, forKeyword: AEKeyword(keyDirectObject))
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAppleEvent(event, error: &error)
        if (error?["NSAppleScriptErrorNumber"] as? NSNumber)?.intValue == -1743 { throw Problem.automation }
        guard error == nil, let result else { throw Problem.uncertain }
        if result.descriptorType == typeAEList { return result }
        switch result.stringValue {
        case "ok": return result
        case "changed": throw Problem.changed
        case "missing": throw Problem.unavailable
        default: throw Problem.uncertain
        }
    }

    static func blankWordTarget(for review: UUID) throws -> WordTarget {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: wordApp)
        guard apps.count == 1, let app = apps.first else { throw Problem.unavailable }
        let result = try execute(inspectWord, [])
        guard result.numberOfItems == 3, let id = result.atIndex(1)?.int32Value, id != 0,
              let name = result.atIndex(2)?.stringValue, !name.isEmpty,
              let path = result.atIndex(3)?.stringValue, !path.isEmpty,
              !app.isTerminated else { throw Problem.changed }
        return WordTarget(windowID: Int(id), name: name, fullName: path, pid: app.processIdentifier, review: review)
    }

    static func wordMatches(_ readback: String, body: String) -> Bool {
        // Word terminates the final paragraph with a carriage return.
        func normalize(_ s: String) -> String {
            s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        }
        let expected = normalize(body), actual = normalize(readback)
        return actual == expected || actual == expected + "\n"
    }

    static func writeReviewedWord(_ target: WordTarget, body: String, review: UUID,
                                  inspect: (UUID) throws -> WordTarget = blankWordTarget,
                                  claim: () throws -> Void,
                                  write: (WordTarget, String) throws -> Void = fillWord) throws {
        guard target.review == review, try inspect(review) == target else { throw Problem.changed }
        try claim()
        try write(target, body)
    }

    static func fillWord(_ target: WordTarget, body: String) throws {
        guard NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier == wordApp,
              let windowID = Int32(exactly: target.windowID) else { throw Problem.changed }
        let result = try execute(word, [.init(string: body), .init(boolean: false), .init(int32: windowID),
                                        .init(string: target.name), .init(string: target.fullName)])
        guard result.atIndex(1)?.stringValue == "written", let readback = result.atIndex(2)?.stringValue,
              wordMatches(readback, body: body) else { throw Problem.uncertain }
    }
}

extension AppState {
    /// Reading an existing document is user-initiated. Keep the window identity
    /// in memory only. Editing the draft or switching modes voids this review.
    func reviewBlankWord() {
        guard documentDraft?.kind == .existingBlankWord, !writeLocked, !localBusy else { return }
        if let why = localDenial(for: NativeDocument.wordApp) { draftProblem(why); return }
        let review = reviewVersion
        do {
            let target = try NativeDocument.blankWordTarget(for: review)
            guard review == reviewVersion else { return }
            localFeedback = nil
            wordTarget = target
        } catch {
            wordTarget = nil
            if case NativeDocument.Problem.automation = error {
                draftProblem(tr("请检查系统设置中的 Word 自动化授权。未写入。", "Check Automation access to Word. Nothing written."))
            } else {
                draftProblem(tr("无法核对当前空白 Word 窗口。请在 Word 中选中空白文档后重试。", "Select a blank document in Word and check again. Nothing written."))
            }
        }
    }

    /// The user's rule: in Background and Take over a new Word, TXT or note is
    /// made with no extra click, and the current blank Word document is
    /// checked, then written. Rehearse, or anything else that blocks a local
    /// action, leaves the card for the user. Messages to people are not
    /// documents and still wait for Confirm and send.
    func writeDocumentDirectly() {
        guard let doc = documentDraft, doc.instruction == nil, !writeLocked, !localBusy,
              doc.kind != .existingBlankWord || !doc.body.isEmpty,
              localDenial(for: doc.bundle) == nil else { return }
        if let documentRunner { documentRunner(doc); return }
        if doc.kind == .existingBlankWord && wordTarget == nil {
            reviewBlankWord()
            guard wordTarget != nil, documentDraft == doc else { return }
        }
        createDocument(doc)
    }

    func createDocument(_ doc: DocumentDraft) {
        let app = doc.bundle
        guard doc == documentDraft, doc.instruction == nil, !writeLocked, !localBusy else { return }
        if let why = localDenial(for: app) { draftProblem(why); return }
        let reviewed = wordTarget
        if doc.kind == .existingBlankWord && (reviewed == nil || doc.body.isEmpty) { return }
        let review = reviewVersion
        let activate = effectiveMode == .drive
        let ticket = beginLocal(doc.kind == .notesDrawing ? tr("插入插图", "Inserting picture") : tr("处理文档", "Preparing document"))
        localJob = Task { @MainActor [weak self] in
            guard let self, self.localTicket == ticket, !Task.isCancelled else { return }
            do {
                let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app)
                let result: String
                func claim() throws {
                    guard self.documentDraft == doc, self.claimWrite(ticket: ticket, review: review, app: app) else {
                        throw NativeDocument.Problem.changed
                    }
                }
                switch doc.kind {
                case .newWord, .newText:
                    let plain = doc.kind == .newText
                    let url = try NativeDocument.saveNew(body: doc.body, plain: plain, review: review, claim: claim)
                    self.lastDocument = url
                    var launched = false
                    if let appURL {
                        let config = NSWorkspace.OpenConfiguration()
                        config.activates = activate
                        let opened = try? await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config)
                        launched = opened?.bundleIdentifier == app
                    }
                    if plain {
                        result = launched
                            ? tr("已核对纯文本，文件已交给文本编辑。", "Text verified. File handed to TextEdit.")
                            : tr("纯文本已保存并核对，文本编辑未能打开。可在访达中查看文件。", "Text saved and verified. TextEdit couldn’t open it. Reveal it in Finder.")
                    } else {
                        result = launched
                            ? tr("已核对 DOCX 正文，文件已交给 Word。", "DOCX text verified. File handed to Word.")
                            : tr("DOCX 已保存并核对，但 Word 未能打开。可在访达中查看文件。", "DOCX saved and verified. Word couldn’t open it. Reveal the file in Finder.")
                    }
                case .existingBlankWord:
                    guard let reviewed, self.wordTarget == reviewed else { throw NativeDocument.Problem.changed }
                    try NativeDocument.writeReviewedWord(reviewed, body: doc.body, review: review, claim: claim)
                    result = tr("已写入选定的 Word 文档并核对全文。", "Full text verified in the selected Word document.")
                case .notesDrawing:
                    guard appURL != nil else { throw NativeDocument.Problem.unavailable }
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent("Skydiving-\(ticket.uuidString).png")
                    try NativeDocument.picture().write(to: url, options: .withoutOverwriting)
                    defer { try? FileManager.default.removeItem(at: url) }
                    try claim()
                    let receipt = try NativeDocument.execute(NativeDocument.notes, [.init(string: url.path), .init(boolean: activate)])
                    guard receipt.stringValue == "ok" else { throw NativeDocument.Problem.uncertain }
                    result = tr("已核对新备忘录和 PNG 附件。笔画不可编辑。", "New note and PNG attachment verified. Strokes aren’t editable.")
                }
                guard self.localTicket == ticket else { return }
                self.documentDraft = nil
                self.endLocal(result, ok: true)
            } catch {
                guard self.localTicket == ticket else { return }
                self.wordTarget = nil
                let why: String
                switch error as? NativeDocument.Problem {
                case .changed:
                    self.writeLocked = false
                    why = tr("文档、窗口或草稿有变化，未写入。请重新核对。", "Document, window or draft changed. Check again. Nothing written.")
                case .unavailable:
                    self.writeLocked = false
                    why = tr("请检查目标 App 和空白文档是否可用。", "Check that the app and blank document are available.")
                case .automation:
                    self.writeLocked = false
                    why = tr("系统未允许自动化。请检查 Skydiving 的授权。", "Check Skydiving in System Settings → Privacy & Security → Automation.")
                default:
                    why = tr("无法确认结果，已停止。请检查目标应用，未自动重试。", "Result unverified. Check the app. No retry was made.")
                }
                self.endLocal(why, ok: false)
            }
        }
    }
}
