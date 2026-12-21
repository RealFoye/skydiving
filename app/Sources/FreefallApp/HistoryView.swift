import FreefallClient
import FreefallCore
import SwiftUI

/// History: tasks by day, each action with its six clocks
/// (See, Send, Think, Act, App, Check). 780 x 520.
struct HistoryView: View {
    @ObservedObject var state: AppState
    @ObservedObject private var language = LanguageStore.shared
    @ViewState var selection: String?
    @ViewState var query = ""

    var filtered: [TaskRecord] {
        Self.filter(state.tasks, matching: query)
    }

    static func filter(_ tasks: [TaskRecord], matching query: String) -> [TaskRecord] {
        query.isEmpty ? tasks : tasks.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }

    var groups: [(String, [TaskRecord])] {
        let cal = Calendar.current
        var today: [TaskRecord] = [], yesterday: [TaskRecord] = [], earlier: [TaskRecord] = []
        for t in filtered {
            if cal.isDateInToday(t.started) { today.append(t) } else if cal.isDateInYesterday(t.started) { yesterday.append(t) } else { earlier.append(t) }
        }
        return [(tr("今天", "Today"), today), (tr("昨天", "Yesterday"), yesterday), (tr("更早", "Earlier"), earlier)].filter { !$0.1.isEmpty }
    }

    static func detailTask(from tasks: [TaskRecord], matching query: String, selection: String?) -> TaskRecord? {
        let visible = filter(tasks, matching: query)
        return visible.first { $0.id == selection } ?? visible.first { $0.state != "active" } ?? visible.first
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                ForEach(groups, id: \.0) { g in
                    Section(g.0) {
                        ForEach(g.1) { t in row(t).tag(t.id) }
                    }
                }
            }
            .searchable(text: $query, placement: .sidebar, prompt: tr("搜索任务", "Search tasks"))
            .navigationSplitViewColumnWidth(230)
        } detail: {
            if let t = Self.detailTask(from: state.tasks, matching: query, selection: selection) {
                detail(t)
            } else {
                Text(query.isEmpty ? tr("还没有任务", "No tasks yet") : tr("没有匹配的任务", "No tasks match your search")).font(T.body).foregroundStyle(P.ink2)
            }
        }
        .tint(P.canopy)
        .frame(width: 780, height: 520)
        .id(language.drawn)
        .onAppear {
            if selection == nil { selection = Self.detailTask(from: state.tasks, matching: query, selection: nil)?.id }
        }
    }

    func row(_ t: TaskRecord) -> some View {
        HStack(spacing: 8) {
            if t.userStopped {
                Image(systemName: "pause.circle").foregroundStyle(P.ink2)
                    .accessibilityLabel(tr("你已停止", "Stopped by you"))
            } else {
                StepGlyph(status: t.state == "active" ? .active : t.landed ? .done : .failed)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(t.title).font(T.body).lineLimit(1)
                Text(t.started.formatted(date: .omitted, time: .shortened)).font(T.caption).foregroundStyle(P.ink3)
            }
            Spacer()
            Text(formatDuration(t.duration)).font(T.mono.monospacedDigit()).foregroundStyle(P.ink3)
        }
        .frame(height: 34)
        .accessibilityElement(children: .combine)
    }

    func detail(_ t: TaskRecord) -> some View {
        let scale = max(1, t.steps.map(\.totalMs).max() ?? 1)
        let waited = t.steps.compactMap(\.waitedMs).reduce(0, +)
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(t.title).font(T.title).foregroundStyle(P.ink)
                    Text(meta(t, waited: waited)).font(T.caption).foregroundStyle(P.ink2)
                }
                if !t.resultNote.isEmpty {
                    Text(t.resultNote).font(T.body).foregroundStyle(P.ink2)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: Theme.Radius.card).fill(P.surfaceSunken))
                }
                legend
                VStack(spacing: 0) {
                    ForEach(Array(t.steps.enumerated()), id: \.1.id) { i, s in
                        actionRow(i + 1, s, caption: t.caption(for: s), rehearsal: t.isRehearsal, scale: scale)
                        if i < t.steps.count - 1 { Divider().overlay(P.hairline) }
                    }
                }
                HStack(spacing: 8) {
                    Button(tr("重新演练", "Replay in Dry-run")) {
                        state.mode = .dryRun
                        state.ask(t.title, replay: true)  // never remembered: the title may be model text
                    }.buttonStyle(SecondaryButton())
                    Button(tr("复制日志", "Copy log")) {
                        let log = t.steps.map { "\($0.line)\t\(String(format: "%.2f s", $0.totalMs / 1000))" }.joined(separator: "\n")
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(log, forType: .string)
                    }.buttonStyle(SecondaryButton())
                    Button(tr("复制简报", "Copy summary")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(t.receiptSummary, forType: .string)
                    }.buttonStyle(SecondaryButton())
                        .help(tr("只复制操作类型、耗时、已知应用和结果。不含任务原文、窗口标题或输入内容。", "Only action types, elapsed times, known apps and results. Excludes requests, titles and typed text."))
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(P.surface)
    }

    func meta(_ t: TaskRecord, waited: Double) -> String {
        let cal = Calendar.current
        let day = cal.isDateInToday(t.started) ? tr("今天", "Today") : cal.isDateInYesterday(t.started) ? tr("昨天", "Yesterday")
            : t.started.formatted(.dateTime.day().month(.abbreviated))
        let mode = t.guidanceOnly == true ? tr("本次仅指引", "Instructions only") : InputMode(rawValue: t.mode)?.title ?? t.mode
        let count = t.guidanceOnly == true ? tr("条回执", "receipts") : tr("项操作", "actions")
        var s = "\(day) \(t.started.formatted(date: .omitted, time: .shortened)) · \(mode) · \(t.steps.count) \(count) · \(String(format: "%.1f s", t.duration))"
        if waited > 0 { s += String(format: tr("，其中等待确认 %.1f 秒", ", %.1f s of it waiting for you"), waited / 1000) }
        if let ms = t.questionWaitMs, ms > 0 {
            s += String(format: tr("，等待回答 %.1f 秒", ", %.1f s waiting for a reply"), ms / 1000)
        }
        return s
    }

    static var clockNames: [String] { Lang.isChinese ? ["观察", "发送", "思考", "执行", "应用", "核对"] : ["See", "Send", "Think", "Act", "App", "Check"] }
    static let clockColors: [Color] = [P.ink3, P.ink3.opacity(0.5), P.canopy, P.canopyHi.opacity(0.6), P.sky, P.sky.opacity(0.45)]

    var legend: some View {
        HStack(spacing: 12) {
            ForEach(0..<6) { i in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2).fill(Self.clockColors[i]).frame(width: 8, height: 8)
                    Text(Self.clockNames[i]).font(T.caption).foregroundStyle(P.ink2)
                }
            }
            HStack(spacing: 4) {
                Hatch().frame(width: 8, height: 8).clipShape(RoundedRectangle(cornerRadius: 2))
                Text(tr("等待确认", "Waited for you")).font(T.caption).foregroundStyle(P.ink2)
            }
        }
        .accessibilityHidden(true)
    }

    func actionRow(_ n: Int, _ s: Step, caption: String, rehearsal: Bool, scale: Double) -> some View {
        let values = [s.see, s.send, s.think, s.act, s.app, s.check].map { $0 ?? 0 }
        let width: Double = 230
        return HStack(spacing: 10) {
            Text("\(n)").font(T.mono).foregroundStyle(P.ink3).frame(width: 16, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(rehearsal && s.line.hasPrefix("done ") ? tr("结束演练", "End preview") : s.line).font(T.mono).foregroundStyle(P.ink).lineLimit(1)
                Text(caption).font(T.caption).foregroundStyle(P.ink3).lineLimit(1)
                if !s.receiptStamp.isEmpty {
                    Text(s.receiptStamp).font(T.caption).foregroundStyle(P.ink2).lineLimit(1)
                        .help(tr("收到回执时距任务开始的时间和前台应用。", "Elapsed time and foreground app at receipt."))
                }
            }
            .frame(width: 170, alignment: .leading)
            Image(systemName: s.ok ? "checkmark" : "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(s.ok ? P.canopy : P.cutaway)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 1) {
                    ForEach(0..<6) { i in
                        let w = max(0, values[i] / scale * width)
                        if w > 0 {
                            if i == 3, let waited = s.waitedMs, waited > 0 {
                                let ww = min(w, waited / scale * width)
                                HStack(spacing: 0) {
                                    RoundedRectangle(cornerRadius: 2).fill(Self.clockColors[3]).frame(width: max(1, w - ww))
                                    Hatch().frame(width: ww).clipShape(RoundedRectangle(cornerRadius: 2))
                                }
                            } else {
                                RoundedRectangle(cornerRadius: 2).fill(Self.clockColors[i]).frame(width: max(1.5, w))
                            }
                        }
                    }
                }
                .frame(width: width, height: 10, alignment: .leading)
                if let waited = s.waitedMs, waited > 0 {
                    Text(String(format: tr("等待确认 %.1f 秒", "waited %.1f s for you"), waited / 1000)).font(.system(size: 9.5)).foregroundStyle(P.hold)
                }
            }
            .help(zip(Self.clockNames, values).map { "\($0) \(Int($1)) ms" }.joined(separator: "  "))
            Spacer()
            Text(String(format: "%.2f s", s.totalMs / 1000)).font(T.monoStrong.monospacedDigit()).foregroundStyle(P.ink)
                .fixedSize().frame(width: 58, alignment: .trailing)
        }
        .padding(.vertical, 9)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tr("操作 \(n)，\(caption)，用时 \(String(format: "%.1f", s.totalMs / 1000)) 秒，思考 \(Int(s.think ?? 0)) 毫秒，执行 \(Int(s.act ?? 0)) 毫秒", "Action \(n), \(caption), \(String(format: "%.1f", s.totalMs / 1000)) seconds: think \(Int(s.think ?? 0)) milliseconds, act \(Int(s.act ?? 0))"))
    }
}

/// Amber diagonal stripes for time spent waiting on a confirmation.
struct Hatch: View {
    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(P.hold.opacity(0.25)))
            var x: CGFloat = -size.height
            while x < size.width {
                var p = Path()
                p.move(to: CGPoint(x: x, y: size.height))
                p.addLine(to: CGPoint(x: x + size.height, y: 0))
                ctx.stroke(p, with: .color(P.hold), lineWidth: 1.6)
                x += 4
            }
        }
    }
}
