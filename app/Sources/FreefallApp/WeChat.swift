import AppKit
import ApplicationServices
import FreefallClient
import FreefallCore

/// Only a named section inside a single search results list can establish
/// identity. A nearby text match (especially a message) is never a result.
enum WeChatSearch {
    static let app = "com.tencent.xinWeChat"
    enum Issue: Error { case search, identity, editor, unverified }
    struct Row {
        let name: String
        let selectable: Bool
    }
    static func candidate(_ rows: [Row], for draft: ChatDraft) -> Int? {
        var category: ChatDraft.Kind?
        var hits: [Int] = []
        for (index, row) in rows.enumerated() {
            switch row.name.lowercased() {
            case "群聊", "群组", "group chats", "groups": category = .group
            case "联系人", "好友", "contacts", "friends": category = .person
            case "公众号", "聊天记录", "服务", "小程序", "更多", "official accounts", "chat history",
                 "services", "mini programs", "more", "search the web", "搜一搜", "网络结果", "视频号", "channels":
                category = nil
            default:
                if !row.selectable { category = nil }
                else if category == draft.kind && row.name == draft.recipient { hits.append(index) }
            }
        }
        return hits.count == 1 ? hits.first : nil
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
                rows.append(Row(name: name, selectable: child.enabled && child.actions.contains(kAXPressAction)))
            }
            if let i = candidate(rows, for: draft) { hits.append(children[i]) }
            else if rows.contains(where: { $0.name == draft.recipient }) { throw Issue.identity }
        }
        guard hits.count == 1, let hit = hits.first else { throw Issue.identity }
        return hit
    }

    static func fill(_ draft: ChatDraft, pid: pid_t) async throws {
        let appNode = AXNode.application(pid: pid)
        AXUIElementSetMessagingTimeout(appNode.element, 0.4)
        try await Task.sleep(for: .milliseconds(350))
        var searches: [(AXNode, AXNode)] = []
        for window in appNode.windows {
            for field in try nodes(window) where searchField(field) { searches.append((window, field)) }
        }
        guard searches.count == 1, let (window, field) = searches.first, field.pid == pid,
              field.value == "" || field.value == draft.recipient else { throw Issue.search }
        try Task.checkCancellation()
        guard field.set(kAXFocusedAttribute, kCFBooleanTrue),
              field.set(kAXValueAttribute, draft.recipient as CFString) else { throw Issue.search }
        try await Task.sleep(for: .milliseconds(500))
        let hit = try result(window, field: field, draft: draft)
        try Task.checkCancellation()
        guard field.value == draft.recipient, hit.pid == pid, hit.perform(kAXPressAction) else { throw Issue.identity }
        try await Task.sleep(for: .milliseconds(450))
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
        try Task.checkCancellation()
        guard header(title.value ?? title.title, matches: draft), editor.value == "",
              editor.set(kAXValueAttribute, draft.body as CFString) else { throw Issue.editor }
        guard editor.value == draft.body, header(title.value ?? title.title, matches: draft) else { throw Issue.unverified }
        // Deliberately no Return, clipboard paste, coordinate click or Send.
    }
}

extension AppState {
    func prepareChat(_ chat: ChatDraft) {
        guard chat.valid, chat == chatDraft else { return }
        if let why = localDenial(for: WeChatSearch.app) { draftProblem(why); return }
        guard AXPermission.trusted, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: WeChatSearch.app) else {
            draftProblem(tr("请检查微信安装和辅助功能权限。草稿保留，未发送。", "Check WeChat and Accessibility. Draft kept, nothing sent."))
            return
        }
        let ticket = beginLocal(tr("核对微信对象", "Checking WeChat"))
        let config = NSWorkspace.OpenConfiguration()
        config.activates = effectiveMode == .drive
        localJob = Task { @MainActor [weak self] in
            guard let self, self.localTicket == ticket, !Task.isCancelled else { return }
            do {
                let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
                guard self.localTicket == ticket else { return }
                guard app.bundleIdentifier == WeChatSearch.app else { throw WeChatSearch.Issue.search }
                let pid = app.processIdentifier
                let worker = Task.detached { try await WeChatSearch.fill(chat, pid: pid) }
                try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                guard self.localTicket == ticket else { return }
                self.chatDraft = nil
                self.endLocal(tr("已填入微信草稿，请核对后自己发送。", "Draft filled. Review and send in WeChat."), ok: true)
            } catch {
                guard self.localTicket == ticket else { return }
                self.endLocal(tr("无法唯一核对聊天对象或空白输入框。草稿保留，未发送。", "Couldn’t verify the chat or an empty editor. Draft kept. Nothing sent."), ok: false)
            }
        }
    }
}
