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
    var channel: ChatChannel = .wechat
    var valid: Bool {
        let name = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
        return name == recipient && !name.isEmpty && name.count <= 64 &&
            !["这个", "群", "群聊", "QQ群", "QQ", "他们", "她们", "他", "她", "对方", "他人", "公众号", "那个人", "联系人", "微信"].contains(name)
            && !name.contains("公众号") && !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !recipient.contains(where: \.isNewline) && !body.contains(where: \.isNewline)
    }

    static func parse(_ text: String) -> Self? {
        // Parse the delivery verb before classifying the target. A 群 in the
        // message body, or 发 in a name like 研发群, cannot select the chat.
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"[，,；;]\s*(?:先)?(?:只(?:保存|存|写|填)(?:为)?草稿|不(?:要)?发送|别发|不要发)[。！]?$"#, with: "", options: .regularExpression)
        let verb = #"发(?:送)?(?=给|微信|一|个|条|消息|信息|说|[ :：，,])|私信|告诉|发送|send\b"#
        guard input.range(of: #"微信|wechat|群聊|群里|群中|群\s*发"#, options: [.regularExpression, .caseInsensitive]) != nil,
              let split = input.range(of: verb, options: [.regularExpression, .caseInsensitive])
                ?? input.range(of: "说") ?? input.range(of: "发", options: .backwards) else { return nil }
        let trim = CharacterSet(charactersIn: " \t，,:：。“”「」\"")
        func clean(_ s: String, _ pattern: String) -> String {
            s.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
                .trimmingCharacters(in: trim)
        }
        var prefix = String(input[..<split.lowerBound])
        var message = String(input[split.upperBound...])
        let blocked = prefix.range(of: #"不要|取消|别发|先别|不发|不用|停止"#, options: .regularExpression) != nil
            || input.contains(where: \.isNewline)
        if blocked { return Self(kind: .person, recipient: "", body: "") }
        // “用微信发一条消息给小琳，说明天见”. Only split on an explicit
        // separator. Never guess the end of someone's name.
        if let suffix = message.range(of: #"^\s*(?:一条|一个|条|个)?(?:微信|信息|消息)?给"#, options: .regularExpression) {
            let tail = String(message[suffix.upperBound...])
            if let stop = tail.range(of: #"[，,：:]|说|内容是|内容为"#, options: .regularExpression) {
                prefix = String(tail[..<stop.lowerBound])
                message = String(tail[stop.upperBound...])
            } else { return Self(kind: .person, recipient: "", body: tail) }
        }
        // Strip each instruction token once. In 给向阳群, 向 belongs
        // to the name. A final 中/里 can likewise be part of a name.
        var target = clean(prefix, #"^(?:(?:请|麻烦|帮我|帮忙|能不能|打开|使用|用|通过|先|从|去|替我|一下)[ ，,]*)*"#)
        target = clean(target, #"^(?:(?:在|到)?(?:微信|wechat)(?:里面|里|上|中)?[ ，,]*)?(?:给|在|向|到|找)?[ ，,]*"#)
        target = clean(target, #"(?:起草|只写|草拟|拟)(?:一条|一个)?(?:消息|信息|草稿)?$"#)
        let person = target.hasPrefix("联系人") || target.hasPrefix("好友")
        let group = !person && (target.contains("群") || prefix.contains("微信群"))
        if group {
            target = clean(target, #"(?:的?这个(?:群聊|群组|群))?(?:里面|里|中)?[ ，,]*$"#)
        }
        target = clean(target, #"^(?:微信)?(?:联系人|好友|群聊|群组|群|名叫|叫作|叫)[ ，,]*"#)
        message = clean(message, #"^[ ，,：:]*(?:一条|一个|个|条)?(?:微信|消息|信息|短信)?[ ，,：:]*(?:说|内容是|内容为)?[ ，,：:]*"#)
        if ["一个", "一个群", "一个群聊", "某个", "某个群", "某人", "群发"].contains(target)
            || target.contains("这个") || target.contains("公众号") || target.contains("给我") { target = "" }
        return Self(kind: group ? .group : .person, recipient: target, body: message)
    }
}

struct DocumentDraft: Equatable {
    enum Kind { case newWord, newText, existingBlankWord, notesDrawing }
    var kind: Kind
    var body: String

    var instruction: String? = nil

    static func parse(_ text: String) -> Self? {
        guard text.count <= 2000, SearchIntent.parse(text) == nil else { return nil }
        if let match = writing(text) { return match }
        guard !RequestRouting.compound(text) else { return nil }
        let insert = text.range(of: #"(?:输入|写入|写下|写上|内容是|内容为|打上|键入)"#, options: .regularExpression)
        let command = text[..<(insert?.lowerBound ?? text.endIndex)].lowercased()
        guard !["不要", "别帮", "别打开", "发送", "删除", "发给"].contains(where: command.contains),
              command.range(of: #"微信|wechat|群里|群中|群\s*发"#, options: .regularExpression) == nil else { return nil }
        if command.contains("备忘录") && command.contains("画") && command.contains("猪") {
            return Self(kind: .notesDrawing, body: "")
        }
        guard command.range(of: #"(?<![a-z])(?:word(?![a-z])|(?:沃德|ward)\s*文档)"#, options: .regularExpression) != nil else { return nil }
        let new = ["新建", "新开", "新的", "创建", "打开一个"].contains(where: command.contains)
        guard new || insert != nil else { return nil }
        // Don't turn a request for composed text or a later operation into a blank document.
        if insert == nil && command.range(of: #"写|起草|生成|拟|查找|打印|保存|转发|如果|别|取消"#, options: .regularExpression) != nil {
            return nil
        }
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
        guard searchBoard == nil, effectiveMode != .guide, demo != .running else { return false }
        guard !writeLocked || !hasDraft else { return true }
        if let doc = DocumentDraft.parse(text) {
            // In Take over, native drawing is a real desktop task. An
            // attachment remains available by explicitly asking for a PNG.
            if doc.kind == .notesDrawing && effectiveMode == .drive && RequestRouting.canvas(text) { return false }
            deliveryRequested = false
            documentDraft = doc
            chatDraft = nil
        } else if let chat = RequestRouting.localChat(text) {
            deliveryRequested = RequestRouting.wantsDelivery(text)
            chatDraft = chat
            documentDraft = nil
        } else { return false }
        writeLocked = false
        reviewVersion = UUID()
        refreshSuggestions()
        wordTarget = nil
        localElapsedMS = nil
        reviewInput = nil
        localFeedback = nil
        floatingNotice = nil
        if overlay.model.confirm == nil { overlay.model.set(state: .idle) }
        return true
    }

    /// Only an explicit user request can enter a local helper. They
    /// don't gain authority from a model, and cannot promote a simulated run.
    func localDenial(for app: String, continuing: Bool = false, afterWrite: Bool = false, search: SearchBoard? = nil) -> String? {
        guard searchBoard === search else { return tr("请先关闭检索面板。", "Close the search panel first.") }
        guard laneBoard == nil else { return tr("请先关闭并行任务面板。", "Close the parallel tasks panel first.") }
        if writeLocked && !(continuing && afterWrite) { return tr("请先核对上次写入的结果。", "Check the previous write first.") }
        guard disclosureAccepted else { return tr("请先确认数据共享说明。", "Review data sharing first.") }
        guard effectiveMode == .background || (effectiveMode == .drive && driveConsent) else {
            return tr("仅预览。要执行，请选后台或接管并使用非演示模型。", "Preview only. Select Background or Take over and a non-demo model.")
        }
        if captureMode == .app {
            let names = [NativeDocument.textApp: ["文本编辑", "文本编辑器", "textedit"], "com.microsoft.Word": ["microsoft word", "word"], "com.apple.Notes": ["备忘录", "notes"],
                         "com.tencent.xinWeChat": ["微信", "wechat"], "com.tencent.qq": ["qq", "腾讯qq"]]
            guard let target = sharedApp, names[app]?.contains(target.lowercased()) == true else {
                return tr("私密模式限制了目标应用。请先检查分享范围。", "Private mode limits the target. Check the selected app.")
            }
        }
        if (localBusy && !continuing) || live || listening || transcribing || demo == .running || !pendingText.isEmpty ||
            session?.providingGuidance == true ||
            TaskBook.activeIndex(session: brainSession, in: tasks) != nil || overlay.model.confirm != nil {
            return tr("请先结束当前任务。", "Finish the current task first.")
        }
        return nil
    }

    func beginLocal(_ label: String, showCursor: Bool = true) -> UUID {
        localStarted = .now
        writeReadyMS = nil
        localElapsedMS = nil
        localTicket = UUID()
        localFeedback = nil
        localBusy = true
        overlay.model.onStop = { [weak self] in self?.stop() }
        overlay.model.set(state: .working, text: label)
        if showCursor { overlay.model.indicateAction() }
        return localTicket
    }

    static func elapsedMS(_ start: ContinuousClock.Instant) -> Int {
        let t = start.duration(to: .now).components
        return Int(t.seconds * 1000 + t.attoseconds / 1_000_000_000_000_000)
    }

    /// Claim one write immediately before the external call. A missing reply
    /// never gives the same review permission to submit a second write.
    func claimWrite(ticket: UUID, review: UUID, app: String) -> Bool {
        let matches: Bool
        if let chatDraft {
            matches = app == chatDraft.channel.bundle && chatDraft.valid && !requiresNameChoice
        } else if let documentDraft {
            matches = app == documentDraft.bundle && documentDraft.instruction == nil
        } else { return false }
        guard matches, localBusy, localTicket == ticket, review == reviewVersion,
              localDenial(for: app, continuing: true) == nil else { return false }
        writeReadyMS = localStarted.map(Self.elapsedMS)
        writeLocked = true
        return true
    }

    func endLocal(_ result: String, ok: Bool) {
        localElapsedMS = localStarted.map(Self.elapsedMS)
        localStarted = nil
        localBusy = false
        localJob = nil
        if ok {
            writeLocked = false
            reviewInput = nil
        }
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
        deliveryRequested = false
        documentDraft = nil
        chatDraft = nil
        wordTarget = nil
        reviewInput = nil
        writeLocked = false
        localFeedback = nil
    }
}

struct DraftEditor: View {
    @ObservedObject var state: AppState
    @Environment(\.onboardingStatic) private var sample
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let raw = state.reviewInput {
                Text(tr("听到的原话", "Heard")).font(T.caption).foregroundStyle(OB.ink2)
                Text(raw).font(T.callout).lineLimit(3).textSelection(.enabled)
            }
            if state.writeLocked && !state.localBusy {
                Text(tr("本次请求已锁定，避免重复写入。请先查看目标应用。", "This request is locked to prevent a duplicate. Check the target app first."))
                    .font(T.body).fixedSize(horizontal: false, vertical: true)
                Button(tr("关闭这份草稿", "Dismiss draft")) { state.discardDraft() }.buttonStyle(OBSecondaryButton())
            } else if let chat = Binding($state.chatDraft) {
                HStack {
                    Text(chat.wrappedValue.channel.title + tr(" · 核对对象", " · Check chat")).font(T.headline)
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
                    TextField(tr("完整备注或群名", "Exact contact or group name"), text: chat.recipient)
                    TextField(tr("消息正文", "Message"), text: chat.body)
                }
                if state.requiresNameChoice {
                    Text(tr("有相似名称，请选择或修改上方名称", "Similar names found. Choose one or edit the name above."))
                        .font(T.callout).fixedSize(horizontal: false, vertical: true)
                    ForEach(Array(state.nameSuggestions.prefix(2)), id: \.self) { name in
                        Button { state.chooseRecipient(name) } label: {
                            Text(name).fixedSize(horizontal: false, vertical: true)
                        }.buttonStyle(OBSecondaryButton())
                    }
                    Button(tr("保留输入的名称", "Keep the entered name")) {
                        state.chooseRecipient(chat.wrappedValue.recipient)
                    }.buttonStyle(LinkButton())
                }
                if !state.savedRecipients.isEmpty && !sample {
                    Menu(tr("从常用名称选择", "Choose a saved name")) {
                        ForEach(state.savedRecipients, id: \.self) { name in
                            Button(name) { state.chooseRecipient(name) }
                        }
                    }.fixedSize()
                }
                Text(state.deliveryRequested
                     ? tr("确认后将向上方对象发送这条消息。若无法核实对象、正文或发送按钮，将停止。", "Confirm to send this message. Stops if the recipient, message or Send button cannot be verified.")
                     : tr("仅填写草稿，不会发送。重名或看不清时停止。", "Draft only. Stops on unclear or duplicate names."))
                    .font(T.caption).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
                actions(title: state.deliveryRequested ? tr("确认并发送", "Confirm and send") : tr("只填草稿", "Fill draft"),
                        disabled: !chat.wrappedValue.valid || state.requiresNameChoice) {
                    state.prepareChat(chat.wrappedValue, send: state.deliveryRequested)
                }
            } else if let doc = Binding($state.documentDraft) {
                if doc.wrappedValue.kind == .notesDrawing {
                    HStack(spacing: 14) {
                        PigDrawing().frame(width: 98, height: 80)
                        Text(tr("要用原生画笔，请切换到接管模式后再说一次，绘制时会使用鼠标。也可以把这张静态插图放入新备忘录，笔画不可编辑。", "For pen strokes, ask again in Take over mode. Drawing uses your pointer. You can also insert this static image into a new note."))
                            .font(T.body).fixedSize(horizontal: false, vertical: true)
                    }
                } else if let instruction = doc.wrappedValue.instruction {
                    Text(instruction).font(T.body).lineLimit(4)
                    Text(tr("只把写作要求交给模型。正文生成后直接写入。", "Only the writing request goes to the model. The draft is written as soon as it is ready.")).font(T.caption)
                } else {
                    Text(doc.wrappedValue.kind == .newText ? tr("文本编辑 · 新建纯文本", "TextEdit · New text file") :
                         doc.wrappedValue.kind == .newWord ? tr("Word · 新建文档", "Word · New document") : tr("Word · 只写入当前空白文档", "Word · Current blank document only")).font(T.headline)
                    TextField(tr("输入正文，留空可新建空白文档", "Document text, or leave blank for a new file"), text: doc.body, axis: .vertical).lineLimit(1...4)
                }
                let existing = doc.wrappedValue.kind == .existingBlankWord
                if existing, let target = state.wordTarget {
                    Text(tr("仅写入已核对的窗口", "Checked window only")).font(T.caption)
                    Text(target.name).font(T.headline).lineLimit(2).truncationMode(.middle)
                    Text(target.fullName).lineLimit(2).truncationMode(.middle).font(T.caption).textSelection(.enabled)
                }
                let compose = doc.wrappedValue.instruction != nil
                let action = compose ? tr("重新生成正文", "Retry drafting") :
                    doc.wrappedValue.kind == .newText ? tr("创建并用文本编辑打开", "Create and open in TextEdit") :
                    doc.wrappedValue.kind == .notesDrawing ? tr("插入新备忘录", "Insert in new note") :
                    doc.wrappedValue.kind == .newWord ? tr("创建并打开 Word 文档", "Create and open in Word") : state.wordTarget == nil ? tr("核对当前空白文档", "Check blank document") : tr("写入已核对的文档", "Write to checked document")
                actions(title: action, disabled: !compose && existing && doc.wrappedValue.body.isEmpty) {
                    if compose { state.startWriting() }
                    else if existing && state.wordTarget == nil { state.reviewBlankWord() }
                    else { state.createDocument(doc.wrappedValue) }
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
