import Foundation
import FreefallCore

/// Names are entered by the user. Never enumerate contacts or persist chat
/// search results. Pinyin is for ranking suggestions only, never for writing.
struct RecipientHint: Equatable {
    let name: String
    let kind: ChatDraft.Kind?
    let key: String

    static func key(_ name: String) -> String {
        let latin = name.applyingTransform(.toLatin, reverse: false) ?? name
        return latin.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "zh_CN"))
            .filter { $0.isLetter || $0.isNumber }
    }

    static func parse(_ input: String) -> [Self] {
        var entries = [Self]()
        for token in input.components(separatedBy: CharacterSet(charactersIn: ",，、;；\n")) {
            var name = token.trimmingCharacters(in: .whitespacesAndNewlines)
            var kind: ChatDraft.Kind?
            for prefix in ["群聊：", "群聊:", "联系人：", "联系人:"] where name.hasPrefix(prefix) {
                kind = prefix.hasPrefix("群聊") ? .group : .person
                name = String(name.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                break
            }
            guard !name.isEmpty, name.count <= 60, !name.contains("公众号") else { continue }
            if kind == nil && name.hasSuffix("群") { kind = .group }
            guard !entries.contains(where: { $0.name == name && $0.kind == kind }) else { continue }
            entries.append(Self(name: name, kind: kind, key: key(name)))
            if entries.count == 80 { break }
        }
        return entries
    }

    // For longer names, allow one inserted, omitted or substituted
    // romanized letter in addition to homophones (mo / mou). No auto-pick.
    static func closeSpelling(_ a: String, _ b: String) -> Bool {
        guard min(a.count, b.count) >= 6, abs(a.count - b.count) <= 1 else { return false }
        if a.count == b.count { return zip(a, b).filter { $0 != $1 }.count == 1 }
        let (shorter, longer) = a.count < b.count ? (a, b) : (b, a)
        let common = zip(shorter, longer).prefix { $0 == $1 }.count
        return shorter.dropFirst(common) == longer.dropFirst(common + 1)
    }

    static func matches(_ chat: ChatDraft, in entries: [Self]) -> [String] {
        let name = chat.recipient
        guard !name.isEmpty, name.count <= 64 else { return [] }
        let heard = key(name)
        guard !heard.isEmpty else { return [] }
        var matches: [(Int, String)] = []
        for hint in entries where hint.kind == nil || hint.kind == chat.kind {
            guard hint.name != name, !matches.contains(where: { $0.1 == hint.name }) else { continue }
            if hint.key == heard {
                matches.append((0, hint.name))
            } else if name.count >= 3 && name.count == hint.name.count &&
                        (closeSpelling(heard, hint.key) || zip(name, hint.name).filter({ $0.0 != $0.1 }).count == 1) {
                matches.append((1, hint.name))
            }
        }
        return matches.sorted { $0.0 < $1.0 }.map(\.1)
    }
}

extension AppState {
    var savedRecipients: [String] {
        let matching = savedNames.filter { $0.kind == nil || $0.kind == chatDraft?.kind }
        return Array(Set(matching.map(\.name))).sorted()
    }

    var requiresNameChoice: Bool {
        !nameSuggestions.isEmpty && !nameChosen
    }

    func refreshSuggestions() {
        nameChosen = false
        nameSuggestions = chatDraft.map { RecipientHint.matches($0, in: savedNames) } ?? []
    }

    func chooseRecipient(_ name: String) {
        guard var chat = chatDraft, !localBusy, !writeLocked else { return }
        let allowed = savedNames.contains { $0.name == name && ($0.kind == nil || $0.kind == chat.kind) }
        guard name == chat.recipient || allowed || nameSuggestions.contains(name) else { return }
        chat.recipient = name
        chatDraft = chat
        nameChosen = true
        localFeedback = nil
    }
}
