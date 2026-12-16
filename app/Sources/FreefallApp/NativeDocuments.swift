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

enum NativeDocument {
    enum Problem: Error { case unreadable, changed, unavailable, automation, uncertain }
    static func docx(_ body: String) throws -> Data {
        let text = NSAttributedString(string: body, attributes: [.font: NSFont.systemFont(ofSize: 14)])
        let data = try text.data(from: NSRange(location: 0, length: text.length),
                                 documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML])
        let back = try NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil)
        guard data.starts(with: [80, 75]), back.string.trimmingCharacters(in: .newlines) == body.trimmingCharacters(in: .newlines) else {
            throw Problem.unreadable
        }
        return data
    }

    static func writeDocx(_ body: String, to url: URL) throws {
        let data = try docx(body)
        try data.write(to: url, options: .withoutOverwriting)
        guard try Data(contentsOf: url) == data else { throw Problem.uncertain }
    }

    @MainActor static func picture() throws -> Data {
        let r = ImageRenderer(content: PigDrawing().frame(width: 640, height: 520))
        r.scale = 2
        guard let image = r.cgImage, let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw Problem.unreadable
        }
        return data
    }

    // Both programs are constants. The transcript or file URL is an Apple
    // event argument, never executable source. No shell or keystrokes.
    static let word = """
    on applydraft(plainText, bringForward)
        with timeout of 8 seconds
        tell application id "com.microsoft.Word"
            if (count of documents) is 0 then return "missing"
            set targetDoc to active document
            set original to content of text object of targetDoc
            if original is not "" and original is not (ASCII character 13) then return "changed"
            if (count of tables of targetDoc) > 0 or (count of inline shapes of targetDoc) > 0 or (count of shapes of targetDoc) > 0 then return "changed"
            if (content of text object of targetDoc) is not original then return "changed"
            set content of text object of targetDoc to plainText
            if (content of text object of targetDoc) does not start with plainText then return "uncertain"
            if bringForward then activate
            return "ok"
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
            set artwork to make new attachment at newNote with data pngFile
            if (count of attachments of newNote) is 0 then return "uncertain"
            if bringForward then
                show newNote
                activate
            end if
            return "ok"
        end tell
        end timeout
    end applydraft
    """

    static func apply(_ source: String, argument: String, activate: Bool) throws {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kASAppleScriptSuite),
            eventID: AEEventID(kASSubroutineEvent), targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: "applydraft"), forKeyword: AEKeyword(keyASSubroutineName))
        let args = NSAppleEventDescriptor.list()
        args.insert(NSAppleEventDescriptor(string: argument), at: 1)
        args.insert(NSAppleEventDescriptor(boolean: activate), at: 2)
        event.setParam(args, forKeyword: AEKeyword(keyDirectObject))
        var error: NSDictionary?
        let result = NSAppleScript(source: source)?.executeAppleEvent(event, error: &error)
        if (error?["NSAppleScriptErrorNumber"] as? NSNumber)?.intValue == -1743 { throw Problem.automation }
        let response: String = result?.stringValue ?? ""
        switch response {
        case "ok": return
        case "changed": throw Problem.changed
        case "missing": throw Problem.unavailable
        default: throw Problem.uncertain
        }
    }
}

extension AppState {
    func createDocument(_ doc: DocumentDraft) {
        let app = doc.kind == .notesDrawing ? "com.apple.Notes" : "com.microsoft.Word"
        guard doc == documentDraft else { return }
        if let why = localDenial(for: app) { draftProblem(why); return }
        let activate = effectiveMode == .drive
        let ticket = beginLocal(doc.kind == .notesDrawing ? tr("插入插图", "Inserting picture") : tr("处理 Word 文档", "Preparing document"))
        localJob = Task { @MainActor [weak self] in
            guard let self, self.localTicket == ticket, !Task.isCancelled else { return }
            do {
                guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app) else {
                    throw NativeDocument.Problem.unavailable
                }
                let result: String
                switch doc.kind {
                case .newWord:
                    let dir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil,
                                                          create: true).appendingPathComponent("Skydiving/Drafts")
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let url = dir.appendingPathComponent("Skydiving-\(ticket.uuidString.prefix(8)).docx")
                    try NativeDocument.writeDocx(doc.body, to: url)
                    self.lastDocument = url
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = activate
                    let opened = try await NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config)
                    guard opened.bundleIdentifier == app else { throw NativeDocument.Problem.uncertain }
                    result = activate ? tr("文档已交给 Word 打开", "Document opened with Word") : tr("文档已交给后台 Word", "Opened in Word in the background")
                case .existingBlankWord:
                    guard !doc.body.isEmpty, !NSRunningApplication.runningApplications(withBundleIdentifier: app).isEmpty else {
                        throw NativeDocument.Problem.unavailable
                    }
                    try NativeDocument.apply(NativeDocument.word, argument: doc.body, activate: activate)
                    result = tr("已写入 Word 并读回核对", "Word text verified")
                case .notesDrawing:
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent("Skydiving-\(ticket.uuidString).png")
                    try NativeDocument.picture().write(to: url, options: .withoutOverwriting)
                    self.lastDocument = url
                    try NativeDocument.apply(NativeDocument.notes, argument: url.path, activate: activate)
                    result = tr("新备忘录里已附上插图", "Illustration attached in Notes")
                }
                guard self.localTicket == ticket else { return }
                self.documentDraft = nil
                self.endLocal(result, ok: true)
            } catch {
                guard self.localTicket == ticket else { return }
                let why: String
                switch error as? NativeDocument.Problem {
                case .changed: why = tr("当前文档有内容，未覆盖。可以新建文档。", "This document isn't blank. Nothing overwritten.")
                case .unavailable: why = tr("请检查目标 App 和空白文档是否可用。", "Check that the app and blank document are available.")
                case .automation: why = tr("系统未允许自动化。请在隐私与安全性里检查 Skydiving 的授权。", "Check Skydiving in System Settings → Privacy & Security → Automation.")
                default: why = tr("无法确认结果，已停止。请检查目标应用，未自动重试。", "Result unverified. Check the app. No retry was made.")
                }
                self.endLocal(why, ok: false)
            }
        }
    }
}
