import Foundation
import FreefallCore

/// Only use a local shortcut when it accounts for the entire request.
/// Other apps and compound tasks belong to the normal desktop planner.
enum RequestRouting {
    static func compound(_ text: String) -> Bool {
        let unquoted = text.replacingOccurrences(of: #"“[^”]*”|「[^」]*」|"[^"]*"|‘[^’]*’"#,
                                                  with: "", options: .regularExpression)
        return unquoted.range(of: #"然后|接着|随后|接下来|同时|并行|最后|第一步|第二步|再把|再将|先.{1,100}(?:再|[，,；;])|[，,；;。\n]\s*(?:再|并|另|等)|(?:^|\n)\s*1[.)、][\s\S]*\n\s*2[.)、]|\b(?:then|in parallel|meanwhile|after that|at the same time)\b"#,
                              options: [.caseInsensitive, .regularExpression]) != nil
    }

    static func canvas(_ text: String) -> Bool {
        text.range(of: #"画笔|绘制|手绘|涂鸦|画一|画个|画小|\b(draw|sketch|paint)\b"#,
                   options: [.regularExpression, .caseInsensitive]) != nil &&
            text.range(of: #"插图|图片附件|插入图片|png"#, options: [.regularExpression, .caseInsensitive]) == nil
    }

    static func localChat(_ text: String) -> ChatDraft? {
        guard !compound(text) else { return nil }
        // Do not infer WeChat just because another app has a 群.
        let split = text.range(of: #"发(?=送|微信|一|个|条|消息|信息|说|[ :：，,])|私信|告诉"#, options: .regularExpression)
        let prefix = text[..<(split?.lowerBound ?? text.endIndex)]
        let qq = prefix.range(of: #"(?<![a-z])q\s*q(?![a-z])|扣扣"#, options: [.regularExpression, .caseInsensitive])
        let wechat = prefix.range(of: #"微信|wechat"#, options: [.regularExpression, .caseInsensitive])
        if let qq, wechat == nil, explicitChannel(text, channel: .qq) {
            var tagged = text
            tagged.replaceSubrange(qq, with: "微信")
            guard var chat = ChatDraft.parse(tagged) else { return nil }
            chat.channel = .qq
            return chat
        }
        if qq != nil { return nil }
        if wechat != nil && !explicitChannel(text, channel: .wechat) { return nil }
        if wechat == nil {
            // A channel-less group request remains a reviewable suggestion.
            // Never steal "在<another app>的...群里" or send it automatically.
            guard text.range(of: #"^(?:请|帮我|麻烦|替我)*(?:给|向|在一个群里)"#, options: .regularExpression) != nil,
                  prefix.range(of: #"用|通过|打开|的|上给|里给|软件|应用|钉钉|飞书|企业微信|[a-zA-Z]{2,}"#, options: .regularExpression) == nil else { return nil }
        }
        return ChatDraft.parse(text)
    }

    static func wantsDelivery(_ text: String) -> Bool {
        guard text.range(of: #"草稿|起草|只写|仅写|暂不|拟一|别发|不发|不要发|不要.{1,8}发送|不用发|先写|先拟|先别|取消|预览|待发送|发不发|能否|能不能|可以吗|吗[？?。]?$|[？?]|暂缓|稍后发|晚点发|定时|如果|等我|draft|don't send"#,
                         options: [.caseInsensitive, .regularExpression]) == nil else { return false }
        return text.range(of: #"发(?:送|微信|一条|个|条|消息|信息|给|一个)|私信|\bsend\b"#,
                          options: [.caseInsensitive, .regularExpression]) != nil
    }

    /// A compact spoken request can prefill a draft. Keep an explicit
    /// delimiter for automatic delivery so "发一个…" cannot imply consent.
    static func literalMessage(_ body: String, in input: String) -> Bool {
        let tail = NSRegularExpression.escapedPattern(for: body) + #"[。 ”」"]*$"#
        return input.range(of: #"(?:说|内容为|内容是|[：:“「"]|消息[，, ]|信息[，, ])\s*["“「]?"# + tail,
                           options: .regularExpression) != nil
    }

    static func explicitChannel(_ text: String, channel: ChatChannel) -> Bool {
        let pattern = channel == .qq ? #"^(?:请|帮我|帮忙|用|通过|在|打开|麻烦|先|到|去|使用|替我|\s)*(?:q\s*q|扣扣)"#
                                   : #"^(?:请|帮我|帮忙|用|通过|在|打开|麻烦|先|到|去|使用|替我|\s)*(?:微信|wechat)"#
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

enum ChatChannel: Equatable {
    case wechat, qq
    var bundle: String { self == .wechat ? "com.tencent.xinWeChat" : "com.tencent.qq" }
    var title: String { self == .wechat ? tr("微信", "WeChat") : "QQ" }
}

extension AppState {
    /// Detect a direct request even when routine auto-actions are on. This
    /// selects an extra reminder only and never authorizes an outgoing send.
    func matchesDirectDelivery(_ chat: ChatDraft, input: String) -> Bool {
        !confirmRisky && deliveryRequested && chat == chatDraft && chat.valid &&
            RequestRouting.explicitChannel(input, channel: chat.channel) &&
            RequestRouting.localChat(input) == chat && RequestRouting.wantsDelivery(input) &&
            input.range(of: #"不要|只写|先不|待会|稍后|晚点发|等到|提醒我|问一下|怎么发|能帮|可以帮|帮我写|看情况|如果|发一份|这段|上面|内容如下|附件|转发|截图|文件|链接|[或和、@]"#, options: .regularExpression) == nil &&
            chat.recipient.range(of: #"^.{2,32}$"#, options: .regularExpression) != nil &&
            RequestRouting.literalMessage(chat.body, in: input) &&
            input.range(of: #"发(?:送|一条|个|条|消息|信息|一个|给)"#, options: .regularExpression) != nil &&
            !requiresNameChoice && localDenial(for: chat.channel.bundle) == nil
    }

    func phaseLabel(_ detail: String?) -> String? {
        guard let detail, detail.hasPrefix("steps:") else { return nil }
        let raw = detail.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard raw.count == 3 else { return nil }
        let parts = raw.compactMap { Int($0) }
        guard parts.count == 3, (2...8).contains(parts[1]), (0..<parts[1]).contains(parts[0]),
              (1...3).contains(parts[2]) else { return nil }
        return parts[2] > 1 ? tr("\(parts[0])/\(parts[1]) · \(parts[2]) 项并行", "\(parts[0])/\(parts[1]) · \(parts[2]) parallel")
            : tr("已完成 \(parts[0])/\(parts[1]) 步", "\(parts[0])/\(parts[1]) steps done")
    }
}
