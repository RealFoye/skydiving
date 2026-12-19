import AppKit
import ApplicationServices
import FreefallClient
import FreefallCore

/// Only a named section inside a single search results list can establish
/// identity. A nearby text match (especially a message) is never a result.
enum WeChatSearch {
    static let app = "com.tencent.xinWeChat"
    enum Issue: Error { case search, identity, editor, duplicate }
    struct Row {
        let name: String
        let selectable: Bool
    }
    static func candidate(_ rows: [Row], for draft: ChatDraft) -> Int? {
        guard draft.valid else { return nil }
        let hits = indices(rows, for: draft)
        return hits.count == 1 && rows[hits[0]].selectable ? hits[0] : nil
    }

    static func indices(_ rows: [Row], for draft: ChatDraft) -> [Int] {
        var category: ChatDraft.Kind?
        var hits: [Int] = []
        for (index, row) in rows.enumerated() {
            switch row.name.lowercased() {
            case "群聊", "群组", "我的群聊", "qq群", "group chats", "groups": category = .group
            case "联系人", "好友", "contacts", "friends": category = .person
            case "公众号", "聊天记录", "服务", "小程序", "更多", "official accounts", "chat history",
                 "services", "mini programs", "more", "search the web", "搜一搜", "网络结果", "视频号", "channels":
                category = nil
            default:
                if category == draft.kind && row.name == draft.recipient { hits.append(index) }
                if !row.selectable { category = nil }
            }
        }
        return hits
    }

    static func header(_ title: String, matches draft: ChatDraft) -> Bool {
        if draft.kind == .person { return title == draft.recipient }
        guard title.hasPrefix(draft.recipient) else { return false }
        return String(title.dropFirst(draft.recipient.count))
            .range(of: #"^\s*[\(（][0-9]+[\)）]$"#, options: .regularExpression) != nil
    }

    static func nodes(_ root: AXNode, limit: Int = 350, descendLists: Bool = false) throws -> [AXNode] {
        var result: [AXNode] = []
        var queue = [root]
        while let next = queue.popLast() {
            try Task.checkCancellation()
            guard result.count < limit else { throw Issue.identity }
            result.append(next)
            if !descendLists && ["AXTable", "AXList", "AXOutline"].contains(next.role) { continue }
            queue.append(contentsOf: next.children.reversed())
        }
        return result
    }

    static func searchField(_ node: AXNode) -> Bool {
        guard node.isText, !node.isSecure, node.enabled, node.isSettable(kAXValueAttribute) else { return false }
        return node.role == "AXSearchField" || node.subrole == "AXSearchField" ||
            (node.role == "AXTextField" && [node.title, node.label, node.string(kAXPlaceholderValueAttribute) ?? ""]
                .contains { ["搜索", "search"].contains($0.lowercased()) })
    }

    static func result(_ window: AXNode, field: AXNode, draft: ChatDraft) throws -> AXNode {
        guard field.value == draft.recipient, let fieldRect = field.frame else { throw Issue.search }
        var hits: [AXNode] = []
        for table in try nodes(window) where ["AXTable", "AXList", "AXOutline"].contains(table.role) {
            guard let rect = table.frame, rect.minY >= fieldRect.minY, rect.minX <= fieldRect.midX,
                  rect.maxX >= fieldRect.midX else { continue }
            let children = table.children
            guard children.count <= 80 else { throw Issue.identity }
            var rows: [Row] = []
            for child in children {
                let labels = try nodes(child, limit: 24, descendLists: true).compactMap { node -> String? in
                    guard node.role == "AXStaticText" else { return nil }
                    return node.value ?? node.title
                }
                let name = labels.first ?? (child.title.isEmpty ? child.label : child.title)
                guard !name.isEmpty else { throw Issue.identity }
                let selectable = child.actions.contains(kAXPressAction) ||
                    (child.role == "AXRow" && child.isSettable(kAXSelectedAttribute))
                rows.append(Row(name: name, selectable: child.enabled && selectable))
            }
            guard indices(rows, for: draft).count <= 1 else { throw Issue.duplicate }
            if let i = candidate(rows, for: draft) { hits.append(children[i]) }
            else if rows.contains(where: { $0.name == draft.recipient }) { throw Issue.identity }
        }
        guard hits.count == 1, let hit = hits.first else { throw Issue.identity }
        return hit
    }

    static func matchesWindow(_ window: AXNode, app: AXNode) -> Bool {
        guard app.windows.contains(where: { CFEqual($0.element, window.element) }),
              !window.children.contains(where: { $0.role == "AXSheet" }) else { return false }
        if let active = app.attr(kAXFocusedWindowAttribute) { return CFEqual(active, window.element) }
        // A background app may not expose a focused window. If it has
        // several windows there is no safe fallback.
        return app.windows.count == 1
    }

    static func fill(_ draft: ChatDraft, pid: pid_t, send: Bool,
                     authorize: () async -> Bool, claim: () async -> Bool) async throws {
        let appNode = AXNode.application(pid: pid)
        AXUIElementSetMessagingTimeout(appNode.element, 0.4)
        try await Task.sleep(for: .milliseconds(350))
        var searches: [(AXNode, AXNode)] = []
        for window in appNode.windows {
            for field in try nodes(window) where searchField(field) { searches.append((window, field)) }
        }
        guard searches.count == 1, let (window, field) = searches.first, field.pid == pid,
              matchesWindow(window, app: appNode),
              field.value == "" || field.value == draft.recipient else { throw Issue.search }
        try Task.checkCancellation()
        guard field.set(kAXFocusedAttribute, kCFBooleanTrue),
              field.set(kAXValueAttribute, draft.recipient as CFString) else { throw Issue.search }
        // Let search settle. Never act on a row which disappeared, was
        // reclassified or became ambiguous between observations.
        var previous: AXNode?
        var selected: AXNode?
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(150))
            guard matchesWindow(window, app: appNode), field.value == draft.recipient else { throw Issue.search }
            do {
                let hit = try result(window, field: field, draft: draft)
                if let previous, CFEqual(previous.element, hit.element) { selected = hit; break }
                previous = hit
            } catch Issue.identity { previous = nil }
        }
        guard let hit = selected, hit.pid == pid, field.value == draft.recipient,
              matchesWindow(window, app: appNode) else { throw Issue.identity }
        try Task.checkCancellation()
        let opened: Bool
        if hit.actions.contains(kAXPressAction) {
            opened = hit.perform(kAXPressAction)
        } else {
            opened = hit.role == "AXRow" && hit.isSettable(kAXSelectedAttribute) &&
                hit.set(kAXSelectedAttribute, kCFBooleanTrue)
        }
        guard opened else { throw Issue.identity }
        var ready: (AXNode, AXNode)?
        for _ in 0..<12 {
            try await Task.sleep(for: .milliseconds(150))
            guard matchesWindow(window, app: appNode) else { throw Issue.identity }
            if let pair = try? editorPair(window, draft: draft, pid: pid) { ready = pair; break }
        }
        guard let (title, editor) = ready, let original = title.value ?? title.string(kAXTitleAttribute) else {
            throw Issue.editor
        }
        func readEditor() -> String? {
            guard matchesWindow(window, app: appNode),
                  let (currentTitle, currentEditor) = try? editorPair(window, draft: draft, pid: pid),
                  CFEqual(title.element, currentTitle.element), CFEqual(editor.element, currentEditor.element),
                  (currentTitle.value ?? currentTitle.title) == original else { return nil }
            return currentEditor.value
        }
        try await VerifiedWrite.fill(draft.body, read: readEditor, claim: claim, submit: {
            editor.set(kAXValueAttribute, draft.body as CFString)
        })
        guard send else { return }
        // Require a named AX control in this conversation. Never try Return,
        // synthetic typing or an estimated click if the control is missing.
        func sendButton() -> AXNode? {
            guard let area = editor.frame, let view = try? nodes(window) else { return nil }
            let buttons = view.filter { node in
                guard node.pid == pid, node.role == "AXButton", node.enabled,
                      node.actions.contains(kAXPressAction), let frame = node.frame,
                      frame.midX > area.midX, frame.midX <= area.maxX + 80,
                      frame.midY >= area.minY, frame.midY <= area.maxY + 80 else { return false }
                return [node.title, node.label].contains { ["发送", "send"].contains($0.lowercased()) }
            }
            return buttons.count == 1 ? buttons.first : nil
        }
        guard let button = sendButton() else { throw VerifiedDelivery.Issue.notSubmitted }
        try await VerifiedDelivery.submit(draft.body, read: {
            guard let area = editor.frame, let heading = title.frame,
                  let view = try? nodes(window, limit: 1100, descendLists: true),
                  let content = readEditor() else { return nil }
            let count = view.filter { node in
                guard node.pid == pid, node.role == "AXStaticText", let frame = node.frame,
                      frame.minY > heading.maxY, frame.maxY <= area.minY,
                      frame.midX > area.midX, frame.maxX <= area.maxX + 20 else { return false }
                return (node.value ?? node.title) == draft.body
            }.count
            return .init(editor: content, outgoing: count)
        }, authorize: authorize, press: {
            guard let current = sendButton(), CFEqual(current.element, button.element),
                  readEditor() == draft.body, !Task.isCancelled else { return false }
            return current.perform(kAXPressAction)
        })
    }

    static func editorPair(_ window: AXNode, draft: ChatDraft, pid: pid_t) throws -> (AXNode, AXNode) {
        guard let box = window.frame else { throw Issue.editor }
        let view = try nodes(window)
        let headers = view.filter { node in
            guard node.role == "AXStaticText", let rect = node.frame, rect.minX > box.minX + box.width * 0.24,
                  rect.midY <= box.minY + 78 else { return false }
            return header(node.value ?? node.title, matches: draft)
        }
        let editors = view.filter { node in
            guard node.role == "AXTextArea", !node.isSecure, node.enabled, let rect = node.frame,
                  rect.minY > box.midY, rect.minX > box.minX + box.width * 0.24 else { return false }
            return node.isSettable(kAXValueAttribute)
        }
        guard headers.count == 1, let title = headers.first, editors.count == 1, let editor = editors.first,
              editor.pid == pid, title.pid == pid else { throw Issue.editor }
        return (title, editor)
    }
}

extension AppState {
    /// Full authority: a message request runs without the Confirm and send
    /// click. An unclear or duplicate name still stops for a choice.
    func runChatDirectly() {
        guard fullAuthority, let chat = chatDraft, chat.valid, !requiresNameChoice, !writeLocked, !localBusy,
              localDenial(for: chat.channel.bundle) == nil else { return }
        if let chatRunner { chatRunner(chat, deliveryRequested); return }
        prepareChat(chat, send: deliveryRequested)
    }

    func prepareChat(_ chat: ChatDraft, send: Bool = false) {
        let bundle = chat.channel.bundle
        let confirmation = confirmRisky
        guard !send || deliveryRequested, chat.valid, chat == chatDraft, !requiresNameChoice, !writeLocked else { return }
        let review = reviewVersion
        if let why = localDenial(for: bundle) { draftProblem(why); return }
        guard AXPermission.trusted, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else {
            draftProblem(tr("请检查目标应用安装和辅助功能权限。草稿保留，未发送。", "Check app installation and Accessibility. Draft kept, nothing sent."))
            return
        }
        let ticket = beginLocal(tr("核对聊天对象", "Checking recipient"))
        let config = NSWorkspace.OpenConfiguration()
        config.activates = effectiveMode == .drive
        localJob = Task { @MainActor [weak self] in
            guard let self, self.localTicket == ticket, !Task.isCancelled else { return }
            do {
                let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
                guard self.localTicket == ticket else { return }
                guard app.bundleIdentifier == bundle else { throw WeChatSearch.Issue.search }
                let pid = app.processIdentifier
                guard self.chatDraft == chat, self.reviewVersion == review else { throw WeChatSearch.Issue.identity }
                let worker = Task.detached {
                    try await WeChatSearch.fill(chat, pid: pid, send: send, authorize: {
                        await MainActor.run {
                            self.localTicket == ticket && self.localBusy && self.writeLocked &&
                                self.reviewVersion == review && self.chatDraft == chat &&
                                self.deliveryRequested && self.confirmRisky == confirmation &&
                                !self.requiresNameChoice &&
                                self.localDenial(for: bundle, continuing: true, afterWrite: true) == nil
                        }
                    }) {
                        await MainActor.run {
                            self.chatDraft == chat && !self.requiresNameChoice &&
                                self.claimWrite(ticket: ticket, review: review, app: bundle)
                        }
                    }
                }
                try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                guard self.localTicket == ticket else { return }
                guard self.reviewVersion == review, self.chatDraft == chat else { throw VerifiedWrite.Issue.uncertain }
                self.chatDraft = nil
                self.deliveryRequested = false
                self.endLocal(send
                    ? tr("已点发送，在会话中看到了新消息。", "Pressed Send and saw a new message in the conversation.")
                    : tr("已核对聊天标题和正文。仅填入草稿，未发送。", "Chat title and draft verified. Not sent."), ok: true)
            } catch {
                guard self.localTicket == ticket else { return }
                let message: String
                if case VerifiedWrite.Issue.changed = error {
                    // The second preflight may find another draft after
                    // claiming the write. No AX write was attempted.
                    self.writeLocked = false
                }
                if case VerifiedDelivery.Issue.notSubmitted = error {
                    message = tr("已填入草稿，但无法核对发送按钮或正文。未点发送，请在聊天中检查。", "Draft filled. Could not verify Send or content. Check the chat. Send was not pressed.")
                } else if self.writeLocked {
                    message = tr("结果未核实。请先检查会话和草稿，不会自动重试。", "Result unverified. Check the conversation and draft. No automatic retry.")
                } else {
                    switch error {
                    case WeChatSearch.Issue.duplicate:
                        message = tr("这个分类下有同名结果。请改用唯一的完整备注或在应用中手动核对。未填入。", "Multiple exact matches. Use a unique name or check in the app. Nothing filled.")
                    case WeChatSearch.Issue.search:
                        message = tr("找不到唯一的空白搜索框。请检查应用窗口或清空搜索后再试。", "Check the app window and clear its search field.")
                    case WeChatSearch.Issue.editor, VerifiedWrite.Issue.changed:
                        message = tr("聊天标题或空白输入框无法核对。请检查是否有原草稿或切换了聊天。未填入。", "Check the chat title and empty editor. Nothing filled.")
                    default:
                        message = tr("找不到唯一匹配。请检查分类和完整名称。未填入，也未发送。", "Check the category and exact name. Nothing filled or sent.")
                    }
                }
                self.endLocal(message, ok: false)
            }
        }
    }
}
