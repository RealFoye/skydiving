import AppKit
import FreefallClient
import FreefallCore
import SwiftUI

/// Only direct user input enters these routes. A replay, model utterance or
/// spoken reply must never cause a second action. Drafts are kept in memory.
struct ChatDraft: Equatable {
    enum Kind: String, CaseIterable { case person, group }
    var kind: Kind
    var recipient: String
    var body: String
    var valid: Bool {
        let name = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
        return name == recipient && !name.isEmpty && name.count <= 64 &&
            !["这个", "群", "群聊", "他", "她", "对方", "他人", "公众号", "那个人", "联系人", "微信"].contains(name)
            && !name.contains("公众号") && !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !recipient.contains(where: \.isNewline) && !body.contains(where: \.isNewline)
    }

    static func parse(_ text: String) -> Self? {
        guard (text.contains("微信") || text.localizedCaseInsensitiveContains("WeChat") || text.contains("群聊") || text.contains("群里") || text.contains("群中")),
              text.range(of: #"发|私信|告诉|说|消息|send\b"#, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        let parts = text.components(separatedBy: CharacterSet(charactersIn: "\n"))
        guard parts.count == 1 else { return Self(kind: .person, recipient: "", body: text) }
        let split = text.range(of: #"发送|发(?=一|个|条|消息|信息|说|给|[ :：，,])|私信|告诉|说|send\b"#, options: [.regularExpression, .caseInsensitive]) ?? text.range(of: "发", options: .backwards)
        let prefix = split.map { String(text[..<$0.lowerBound]) } ?? text
        var message = split.map { String(text[$0.upperBound...]) } ?? ""
        let group = prefix.contains("群")
        var target = prefix.replacingOccurrences(of: #"^.*?(?:微信|[Ww]e[Cc]hat)"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        target = target.replacingOccurrences(of: #"^[ ，,]*(?:给|在|向|到|找)[ ，,]*"#, with: "", options: .regularExpression)
        target = target.replacingOccurrences(of: #"^(?:微信)?(?:联系人|好友|群聊|群组|群|名叫|叫作|叫)"#, with: "", options: .regularExpression)
        target = target.replacingOccurrences(of: #"(?:的?这个(?:群聊|群组|群|联系人|好友))?(?:里面|里|中)?[ ，,]*$"#, with: "", options: .regularExpression)
        let trim = CharacterSet(charactersIn: " ，,:：。 “ ”「」\"")
        target = target.trimmingCharacters(in: trim)
        message = message.replacingOccurrences(of: #"^[ ,，]*(?:(?:一条|一个|个)?(?:微信)?(?:消息|信息|短信)?)[ ，,:：]*(?:说|内容是|内容为)?[ ，,:：]*"#, with: "", options: .regularExpression)
        if ["一个", "一个群", "一个群聊", "某个", "某个群"].contains(target) || target.contains("这个") || target.contains("公众号") || target.isEmpty || target.contains("给我") { target = "" }
        return Self(kind: group ? .group : .person, recipient: target, body: message.trimmingCharacters(in: trim))
    }
}

struct DocumentDraft: Equatable {
    enum Kind { case newWord, existingBlankWord, notesDrawing }
    var kind: Kind
    var body: String

    static func parse(_ text: String) -> Self? {
        let low = text.lowercased()
        guard low.count <= 2000, !low.contains("不要"), !low.contains("别帮"), !low.contains("别打开"),
              !low.contains("发送"), !low.contains("删除"), !low.contains("发给") else { return nil }
        if low.contains("备忘录") && low.contains("画") && low.contains("猪") {
            return Self(kind: .notesDrawing, body: "")
        }
        guard low.contains("word") || low.contains("沃德文档") else { return nil }
        let new = low.contains("新建") || low.contains("新开") || low.contains("新的") || low.contains("创建") || low.contains("打开一个")
        let insert = text.range(of: #"(?:输入|写入|写下|写上|内容是|内容为|打上|键入)"#, options: .regularExpression)
        guard new || insert != nil else { return nil }
        var body = insert.map { String(text[$0.upperBound...]) } ?? ""
        body = body.trimmingCharacters(in: CharacterSet(charactersIn: " ，,：:。"))
        body = body.replacingOccurrences(of: #"(?:这几个字|这几个文字|这些字|这句话)$"#, with: "", options: .regularExpression)
        body = body.trimmingCharacters(in: CharacterSet(charactersIn: " “”“”\"「」"))
        return Self(kind: new ? .newWord : .existingBlankWord, body: body)
    }
}

extension AppState {
    var hasDraft: Bool { chatDraft != nil || documentDraft != nil }

    /// Receiving a request only changes what the bar offers. The user chooses
    /// when to open the editor, including after a failed attempt.
    func draftProblem(_ text: String) {
        localFeedback = text
        voiceFeedback = text
    }

    func routeDraft(_ text: String) -> Bool {
        guard effectiveMode != .guide, demo != .running else { return false }
        if let chat = ChatDraft.parse(text) {
            chatDraft = chat
            documentDraft = nil
        } else if let doc = DocumentDraft.parse(text) {
            documentDraft = doc
            chatDraft = nil
        } else { return false }
        localFeedback = nil
        floatingNotice = nil
        if overlay.model.confirm == nil { overlay.model.set(state: .idle) }
        return true
    }

    /// Local helpers are initiated by the user's explicit draft button. They
    /// don't gain authority from a model, and cannot promote a simulated run.
    func localDenial(for app: String) -> String? {
        guard disclosureAccepted else { return tr("请先确认数据共享说明。", "Review data sharing first.") }
        guard effectiveMode == .background || (effectiveMode == .drive && driveConsent) else {
            return tr("仅预览。要执行，请选后台或接管并使用非演示模型。", "Preview only. Select Background or Take over and a non-demo model.")
        }
        if captureMode == .app {
            let names = ["com.microsoft.Word": ["microsoft word", "word"], "com.apple.Notes": ["备忘录", "notes"],
                         "com.tencent.xinWeChat": ["微信", "wechat"]]
            guard let target = sharedApp, names[app]?.contains(target.lowercased()) == true else {
                return tr("私密模式限制了目标应用。请先检查分享范围。", "Private mode limits the target. Check the selected app.")
            }
        }
        if localBusy || live || listening || transcribing || demo == .running || !pendingText.isEmpty ||
            TaskBook.activeIndex(session: brainSession, in: tasks) != nil || overlay.model.confirm != nil {
            return tr("请先结束当前任务。", "Finish the current task first.")
        }
        return nil
    }

    func beginLocal(_ label: String) -> UUID {
        localTicket = UUID()
        localFeedback = nil
        localBusy = true
        overlay.model.onStop = { [weak self] in self?.stop() }
        overlay.model.set(state: .working, text: label)
        overlay.model.indicateAction()
        return localTicket
    }

    func endLocal(_ result: String, ok: Bool) {
        localBusy = false
        localJob = nil
        localFeedback = result
        voiceFeedback = result
        floatingNotice = ok ? .success(result) : .failure(result)
        if overlay.model.confirm == nil {
            if ok { overlay.model.set(state: .done, text: result) } else { overlay.model.showError(result) }
        }
    }

    func discardDraft() {
        guard !localBusy else { return }
        if hasDraft { floatingNotice = nil; if voiceFeedback == localFeedback { voiceFeedback = nil } }
        documentDraft = nil
        chatDraft = nil
        localFeedback = nil
    }
}

struct DraftEditor: View {
    @ObservedObject var state: AppState
    @Environment(\.onboardingStatic) private var sample
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let chat = Binding($state.chatDraft) {
                HStack {
                    Text(tr("微信 · 核对聊天对象", "WeChat · Check the chat")).font(T.headline)
                    Spacer()
                    if sample {
                        Text(tr("群聊", "Group")).foregroundStyle(OB.accentText)
                    } else {
                    Picker(tr("聊天类型", "Chat type"), selection: chat.kind) {
                        Text(tr("联系人", "Contact")).tag(ChatDraft.Kind.person)
                        Text(tr("群聊", "Group")).tag(ChatDraft.Kind.group)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 170)
                    }
                }
                if sample {
                    Text(chat.wrappedValue.recipient).font(T.headline)
                    Text(chat.wrappedValue.body).font(T.body)
                } else {
                    TextField(tr("完整微信备注或群名", "Exact contact or group name"), text: chat.recipient)
                    TextField(tr("消息正文", "Message"), text: chat.body)
                }
                if !state.vocabulary.isEmpty && !sample {
                    Menu(tr("从常用名称选择", "Choose a saved name")) {
                        ForEach(Array(Set(state.vocabulary)).sorted(), id: \.self) { name in
                            Button(name) { chat.recipient.wrappedValue = name }
                        }
                    }.fixedSize()
                }
                Text(tr("只匹配所选分类中的完整名称，跳过公众号和聊天记录。重名或看不清时停止。请在微信里核对后手动发送。", "Exact names in the selected category only. Official accounts and history are excluded. Review and send manually."))
                    .font(T.caption).foregroundStyle(OB.ink2)
                actions(title: tr("查找并填入草稿", "Find and fill draft"), disabled: !chat.wrappedValue.valid) {
                    state.prepareChat(chat.wrappedValue)
                }
            } else if let doc = Binding($state.documentDraft) {
                if doc.wrappedValue.kind == .notesDrawing {
                    HStack(spacing: 14) {
                        PigDrawing().frame(width: 98, height: 80)
                        Text(tr("暂时不能用备忘录的画笔逐笔画。可以把这张小猪插图放进一条新备忘录，笔画不可编辑。", "I can’t draw with the Notes pen yet. I can insert this picture in a new note. Its strokes won’t be editable."))
                            .font(T.body).fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text(doc.wrappedValue.kind == .newWord ? tr("Word · 新建文档", "Word · New document") : tr("Word · 只写入当前空白文档", "Word · Current blank document only")).font(T.headline)
                    TextField(tr("输入正文，留空可新建空白文档", "Document text, or leave blank for a new file"), text: doc.body, axis: .vertical).lineLimit(1...4)
                }
                let action = doc.wrappedValue.kind == .notesDrawing ? tr("插入新备忘录", "Insert in new note") :
                    doc.wrappedValue.kind == .newWord ? tr("创建并打开 Word 文档", "Create and open in Word") : tr("写入空白文档", "Fill blank document")
                actions(title: action, disabled: doc.wrappedValue.kind == .existingBlankWord && doc.wrappedValue.body.isEmpty) {
                    state.createDocument(doc.wrappedValue)
                }
            }
        }
        .textFieldStyle(.roundedBorder)
        .disabled(state.localBusy)
        .padding(13).background(OB.card, in: RoundedRectangle(cornerRadius: 12))
    }

    func actions(title: String, disabled: Bool, perform: @escaping () -> Void) -> some View {
        HStack {
            Button(tr("取消", "Cancel")) { state.discardDraft() }.buttonStyle(LinkButton())
            if let chat = state.chatDraft, !chat.body.isEmpty {
                Button(tr("复制正文", "Copy message")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(chat.body, forType: .string)
                }.buttonStyle(LinkButton())
            }
            Spacer()
            Button(title, action: perform).disabled(disabled).buttonStyle(OBSecondaryButton())
        }
    }
}
