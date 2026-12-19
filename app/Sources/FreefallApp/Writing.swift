import Foundation
import FreefallCore

extension DocumentDraft {
    var bundle: String {
        switch kind {
        case .notesDrawing: NativeDocument.notesApp
        case .newText: NativeDocument.textApp
        case .newWord, .existingBlankWord: NativeDocument.wordApp
        }
    }

    /// A single document with one body. Only the join between opening it
    /// and providing the body may absorb a workflow connector.
    static func writing(_ input: String) -> Self? {
        guard input.unicodeScalars.count <= 2000 else { return nil }
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        func take(_ pattern: String) -> Bool {
            guard let r = text.range(of: "^(?:" + pattern + ")", options: [.regularExpression, .caseInsensitive]) else { return false }
            text = String(text[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return true
        }
        _ = take(#"(?:请)?(?:帮我|给我)?(?:先)?"#)
        let new = #"(?:新建|新开|创建|打开)(?:一?个|一?份)?(?:新的?)?\s*"#
        let word = #"(?:Word(?![a-z])|(?:沃德|ward)(?=\s*文档))\s*(?:文档)?"#
        let editor = #"(?:文本编辑器?|TextEdit)(?![a-z])\s*"#
        let kind: Kind
        if take(new + word) || take(#"(?:用|在)\s*"# + word + #"(?:里|中)?\s*"# + new + "(?:文档|文件)?") {
            kind = .newWord
        } else if take(#"(?:用|在)\s*"# + editor + #"(?:里|中)?\s*"# + new + "(?:文档|文件)?") ||
                    take(new + editor + "(?:文档|文件)?") {
            kind = .newText
        } else if take(#"(?:在|往)\s*(?:当前的?)?\s*Word\s*(?:的)?(?:空白)?文档(?:里|中)"#) {
            kind = .existingBlankWord
        } else { return nil }
        if kind == .newText && ["", "。"].contains(text) { return Self(kind: kind, body: "") }
        _ = take(#"[，,、。]?\s*(?:然后|接着|再|并且|并)?\s*(?:在里面|在文档里)?\s*(?:请)?(?:帮我|给我)?"#)
        if take(#"(?:输入|写入|写下|写上|内容是|内容为|打上|键入)\s*[：:]?\s*"#) {
            guard !RequestRouting.compound(text), !text.isEmpty else { return nil }
            text = text.replacingOccurrences(of: #"。?$"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"(?:这几个字|这几个文字|这些字|这句话)$"#, with: "", options: .regularExpression)
            if let open = text.first, let close = ["“": "”", "「": "」", "\"": "\"", "‘": "’"][String(open)] {
                guard text.count > 2, text.last.map(String.init) == close else { return nil }
                text = String(text.dropFirst().dropLast())
            }
            guard !text.isEmpty else { return nil }
            return Self(kind: kind, body: text)
        }
        guard text.range(of: #"^(?:起草|撰写|草拟|拟|写(?!入|下|上)|生成).+"#, options: .regularExpression) != nil,
              !RequestRouting.compound(text),
              text.range(of: #"发送|发给|转发|删除|覆盖|另存|保存到|打印|打开|截图|如果|不要写|查找|查一下|根据屏幕|剪贴板|网页上|关掉|关闭"#,
                         options: .regularExpression) == nil else { return nil }
        return Self(kind: kind, body: "", instruction: text)
    }
}

extension AppState {
    /// Only the instruction is sent. A reply may populate an editor, never
    /// an action, filename, target, confirmation, history entry or planner.
    func startWriting(send: ((WritingRequest) -> Bool)? = nil) {
        guard searchBoard == nil else { return }
        guard let doc = documentDraft, let instruction = doc.instruction, !localBusy, !writeLocked else { return }
        guard provider != "Demo", disclosureAccepted, !live, !listening, !transcribing, pendingText.isEmpty,
              TaskBook.activeIndex(session: brainSession, in: tasks) == nil, overlay.model.confirm == nil else {
            draftProblem(tr("请结束其他任务，确认数据共享并选用非演示模型后再生成。", "Finish active tasks, review data sharing and select a non-demo model first."))
            return
        }
        let ticket = beginLocal(tr("正在起草正文", "Drafting text"), showCursor: false)
        writingReview = reviewVersion
        localJob = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(55)) } catch { return }
            guard let self, self.localTicket == ticket, self.writingReview != nil else { return }
            let cancel = self.writingSent
            self.finishWriting(.init(request_id: ticket.uuidString, problem: "timeout"))
            if cancel { self.session?.userStop() }
        }
        if let send {
            if !send(WritingRequest(request_id: ticket.uuidString, instruction: instruction)) { writingUnavailable() }
        } else if status == .connected {
            sendWritingIfReady()
        } else if status != .connecting { connect() }
    }

    func sendWritingIfReady() {
        guard let review = writingReview, !writingSent else { return }
        guard review == reviewVersion, disclosureAccepted, !live, !activeDesktopTask, let instruction = documentDraft?.instruction,
              let session, session.requestWriting(.init(request_id: localTicket.uuidString, instruction: instruction)) else {
            writingUnavailable()
            return
        }
        writingSent = true
    }

    func writingUnavailable() {
        guard writingReview != nil else { return }
        finishWriting(.init(request_id: localTicket.uuidString, problem: "disconnected"))
    }

    func finishWriting(_ result: WritingResult) {
        guard let review = writingReview, localBusy, result.request_id == localTicket.uuidString else { return }
        writingReview = nil
        writingSent = false
        localJob?.cancel()
        guard review == reviewVersion, var doc = documentDraft, doc.instruction != nil,
              disclosureAccepted, result.problem == nil, let text = result.text, text.unicodeScalars.count <= 8000,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            let reason: String
            switch result.problem {
            case "busy": reason = tr("模型还在处理上一项任务，请稍后再生成。", "The model is busy. Try drafting again shortly.")
            case "disconnected": reason = tr("未连上支持起草的模型服务，请检查版本和连接。", "No compatible writing service. Check the connection and version.")
            case "timeout": reason = tr("起草超时，请稍后重试。", "Drafting timed out. Try again.")
            default: reason = tr("没有取得可用正文，未创建文件。", "No usable draft. No file was created.")
            }
            endLocal(reason, ok: false)
            return
        }
        doc.body = text
        doc.instruction = nil
        documentDraft = doc
        endLocal(tr("正文已生成。", "Draft ready."), ok: true)
        localFeedback = nil
        writeDocumentDirectly()
    }
}
