import AppKit
import FreefallClient
import FreefallCore

extension AppState {
    var sourceRouteAvailable: Bool {
        forcedMode == nil && !live && !quietSessions && demo != .running && !writeLocked &&
        captureMode == .screen && (effectiveMode == .background || (effectiveMode == .drive && driveConsent))
    }

    func sendDesktopRequest(_ request: PendingText, session: ClientSession, pointer: ClientState.Point? = nil) {
        sourceBinding = nil
        guard let source = request.source else {
            session.sendText(request.text, replay: request.replay, pointer: pointer)
            return
        }
        guard sourceRouteAvailable, !request.replay, request.text == source.original,
              let current = brainSession, current == session.sessionID,
              localDenial(for: NativeDocument.wordApp) == nil else {
            awaitingTaskStart = false
            let why = tr("任务或分享范围已变更，未开始检索或保存。", "The task or sharing scope changed. No lookup or save started.")
            draftProblem(why)
            overlay.model.showError(why)
            return
        }
        sourceBinding = SourceBinding(source, session: current)
        session.sendText(source.lookup, sourceRequest: source.nonce)
    }

    func updateSourceDocument(_ update: TaskUpdated) {
        let run = TaskBook.run(session: brainSession, task: update.task_id)
        guard let index = tasks.firstIndex(where: { $0.run == run }), tasks[index].localFileReceipt == nil else { return }
        guard var binding = sourceBinding, binding.matches(update, session: brainSession) else {
            // An interrupted or stale lookup has no authority to deliver a file.
            if update.state == "done" {
                tasks[index].localFileReceipt = false
                tasks[index].state = "stopped"
                tasks[index].notes = [tr("未核实文件，未报告保存成功。", "No verified file receipt.")]
                if let pending = sourceBinding, pending.document.lookup == update.title, update.source_request == nil {
                    sourceBinding = nil
                    tasks[index].title = pending.document.original
                    let message = tr("服务未返回匹配的来源信息，未保存。", "The service returned no matching citation. No file saved.")
                    tasks[index].notes = [message]
                    draftProblem(message)
                    overlay.model.showError(message)
                }
            }
            return
        }
        tasks[index].title = binding.document.original
        if update.state == "active" {
            sourceBinding = binding
            return
        }
        guard update.state == "done" || update.state == "stopped" else { return }
        sourceBinding = nil
        tasks[index].localFileReceipt = false
        tasks[index].state = "stopped"
        let missing = tr("无法核对当前公开网页和原文，未保存。请在来源页显示答案及其说明。", "Could not match the excerpt on the current public page. Show the answer with its label. No file saved.")
        tasks[index].notes = [missing]
        guard update.state == "done", let excerpt = update.source_excerpt,
              sourceRouteAvailable, let ownerSession = session, ownerSession.sessionID == binding.session,
              !ownerSession.stopped, localDenial(for: NativeDocument.wordApp) == nil else {
            if update.stop_reason == nil && session?.stopped == false {
                draftProblem(missing)
                overlay.model.showError(missing)
            }
            return
        }
        let document = binding.document, sessionID = binding.session
        let owner = beginLocal(tr("核对网页原文和下载文件夹", "Checking the source and Downloads"), showCursor: false)
        localJob = Task { @MainActor [weak self, weak ownerSession] in
            let proof = await Task.detached(priority: .userInitiated) {
                SourceProof.verify(document, candidate: excerpt)
            }.value
            guard let self, !Task.isCancelled, self.localTicket == owner, self.localBusy else { return }
            var message = missing
            var saved = false
            if let proof {
                do {
                    let folder = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask,
                                                             appropriateFor: nil, create: false)
                    let file = try NativeDocument.saveSource(document, body: proof.body, directory: folder) {
                        guard !Task.isCancelled, self.localTicket == owner, self.sourceRouteAvailable,
                              let ownerSession, self.session === ownerSession, !ownerSession.stopped, self.brainSession == sessionID,
                              self.session?.sessionID == sessionID,
                              self.localDenial(for: NativeDocument.wordApp, continuing: true) == nil,
                              proof.stillCurrent() else { throw NativeDocument.Problem.changed }
                    }
                    self.lastDocument = file
                    saved = true
                    message = tr("已保存并读回「下载」中的 ", "Saved and verified in Downloads — ") + file.lastPathComponent
                } catch NativeDocument.Problem.changed {
                    message = tr("页面或任务已变更，未保存。", "The page or task changed. No file saved.")
                } catch {
                    message = tr("未能确认保存结果，请检查「下载」中的 ", "Save unverified. Check Downloads for ") + document.filename
                }
            }
            if let i = self.tasks.firstIndex(where: { $0.run == run }) {
                self.tasks[i].state = saved ? "done" : "stopped"
                self.tasks[i].localFileReceipt = saved
                self.tasks[i].ended = Date()
                self.tasks[i].notes = [message]
                self.history.save(self.tasks)
            }
            self.endLocal(message, ok: saved)
        }
    }
}
