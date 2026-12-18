import AppKit
import FreefallClient
import FreefallCore
import SwiftUI

private final class PublicSearchPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    var dismiss: () -> Void = {}
    override func cancelOperation(_ sender: Any?) { dismiss() }
}

extension AppDelegate {
    func showSearchPanel() {
        guard let board = state.searchBoard else { return }
        commandPanel?.orderOut(nil)
        if let panel = searchPanel { panel.orderFrontRegardless(); return }
        let screen = (floatingBar?.screen ?? NSScreen.main)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 900, height: 720)
        let size = CGSize(width: min(640, screen.width - 24), height: min(610, screen.height - 24))
        let frame = CGRect(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2, width: size.width, height: size.height)
        let panel = PublicSearchPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                      backing: .buffered, defer: false)
        panel.dismiss = { [weak self, weak board] in
            guard let self, let board, self.state.searchBoard === board else { return }
            if board.busy { board.cancel(); return }
            board.cancel()
            self.searchPanel?.orderOut(nil)
            self.searchPanel = nil
            self.state.searchBoard = nil
            self.refreshIndicator()
            if board.resumeSession { self.state.connect() }
        }
        panel.contentView = NSHostingView(rootView: SearchPanelView(state: state, board: board, dismiss: panel.dismiss)
            .frame(width: size.width, height: size.height))
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isRestorable = false
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.setAccessibilityLabel(tr("Skydiving 公开检索", "Skydiving public search"))
        searchPanel = panel
        panel.orderFrontRegardless()
        refreshIndicator()
    }
}

struct SearchPanelView: View {
    @ObservedObject var state: AppState
    @ObservedObject var board: SearchBoard
    @ObservedObject private var language = LanguageStore.shared
    var dismiss: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                OBChute(size: 24)
                Text(tr("公开检索", "Public search")).font(OB.serif(22))
                Text(board.notice).font(T.callout).foregroundStyle(OB.ink2)
                Spacer()
                if board.busy {
                    Button(tr("停止", "Stop")) { board.cancel() }.buttonStyle(OBSecondaryButton())
                } else {
                    Button(tr("关闭", "Close"), action: dismiss).buttonStyle(LinkButton())
                }
            }
            OBRule()
            if let issue = board.issue {
                Text(issue).font(T.callout).foregroundStyle(OB.danger).fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let run = board.run { results(run) }
                    else { plan }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 5)
            }
            OBRule()
            Text(board.busy
                ? tr("连按两次 Esc 停止。已发送的检索请求无法撤回。",
                     "Press Esc twice to stop. A request already sent can’t be recalled.")
                : tr("仅在本面板保留检索信息。关闭后会清除结果和未保存的编辑。",
                     "Search details stay in this panel. Closing clears results and unsaved edits."))
                .font(T.caption).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
        }
        .padding(18).foregroundStyle(OB.ink)
        .background(OB.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(OB.lineStrong))
        .id(language.drawn).onExitCommand(perform: dismiss)
    }

    private var plan: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("使用 Skydiving 内置的只读浏览面板访问公开网页，不操作原浏览器或登录账户。每项只摘录首条可核对结果的标题与摘要，不运行网页脚本。",
                    "The built-in read-only browser visits public pages. It won’t operate your browser or signed-in account. It displays the first verifiable title and excerpt per query without running page scripts."))
                .font(T.body).fixedSize(horizontal: false, vertical: true)
            if board.intent.requiresPublicChoice {
                Toggle(tr("我同意改用公开检索，不使用指定浏览器、原窗口或登录状态。",
                          "Switch to public search without my requested browser, current tab or signed-in session."),
                       isOn: $board.chosePublic)
                    .font(T.headline).fixedSize(horizontal: false, vertical: true)
            }
            if board.intent.needsTerms {
                Text(tr("原指令含多个范围、其他操作或不明确的内容。请只填写要公开查询的关键词。不会覆盖文档、登录或外发。",
                        "This request has mixed scopes, other actions or unclear terms. Enter only the public queries. No overwrite, sign-in or sending."))
                    .font(T.callout).foregroundStyle(OB.danger).fixedSize(horizontal: false, vertical: true)
            }
            destination
            terms
            Picker(tr("结果", "Results"), selection: $board.plan.output) {
                Text(tr("仅查看", "View only")).tag(SearchPlan.Output.read)
                Text(tr("新 Word", "New Word")).tag(SearchPlan.Output.word)
                Text(tr("新 TXT", "New TXT")).tag(SearchPlan.Output.text)
            }.pickerStyle(.segmented)
            if board.plan.output != .read {
                Text(tr("所有查询核实后按顺序汇入一份草稿，核对后再单独批准保存。",
                        "After every result is verified, review one draft in order and approve saving it separately."))
                    .font(T.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
            }
            if let why = board.outputIssue(state) {
                Text(why + " " + tr("也可选择「仅查看」。", "You can also choose View only."))
                    .font(T.callout).foregroundStyle(OB.danger).fixedSize(horizontal: false, vertical: true)
            }
            if !board.executionAllowed(state), state.disclosureAccepted {
                Text(tr("仅可预览。请选择非演示模型，并使用后台模式或已授权的接管模式。",
                        "Preview only. Choose a non-demo model and Background or authorised Take over."))
                    .font(T.callout).foregroundStyle(OB.danger).fixedSize(horizontal: false, vertical: true)
            }
            if let host = board.plan.source?.host {
                disclosure(host)
                HStack {
                    Spacer()
                    Button(tr("授权依次检索 \(board.plan.queries.count) 项", "Authorise \(board.plan.queries.count) searches in order")) {
                        board.start(state: state)
                    }.buttonStyle(PrimaryButton()).disabled(!board.ready || board.outputIssue(state) != nil ||
                        state.disclosureAccepted && !board.executionAllowed(state))
                }
            }
        }.disabled(board.reading)
    }

    private var destination: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker(tr("检索范围", "Search scope"), selection: $board.plan.destination) {
                ForEach(SearchPlan.Destination.allCases, id: \.self) { choice in
                    Text(choice.caption).tag(choice)
                }
            }
            .disabled(board.intent.plan.destination != .undecided)
            .onChange(of: board.plan.destination) { _, choice in
                if choice != .site { board.clearBrowser(); board.plan.site = "" }
            }
            if board.plan.destination == .site {
                TextField(tr("公开网页，如 https://www.school.edu.cn/", "Public page, e.g. https://www.school.edu.cn/"), text: $board.plan.site)
                    .textFieldStyle(.roundedBorder)
                    .disabled(board.intent.fixedSite || board.selectedPage != nil)
                if !board.intent.fixedSite { browserPicker }
                Text(tr("请核对官网域名并提供无参数的 HTTPS 页面。无法核实本站搜索框时将停止。",
                        "Check the official domain. Use an HTTPS page without query parameters. Only a verified search form on the same site is permitted."))
                    .font(T.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
            } else if let endpoint = board.plan.destination.endpoint {
                Text(verbatim: endpoint).font(T.mono).foregroundStyle(OB.accentText)
            }
        }.padding(12).background(OB.card, in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private var browserPicker: some View {
        if let page = board.selectedPage {
            HStack {
                Text(verbatim: page.source.app + " · " + page.url.absoluteString).font(T.mono).lineLimit(2)
                Spacer()
                Button(tr("解除绑定", "Unlink")) { board.clearBrowser() }.buttonStyle(LinkButton())
            }
        } else if board.browsers.isEmpty {
            Button(tr("从浏览器选择网页…", "Choose a page from a browser…")) { board.listBrowsers(state: state) }
                .buttonStyle(LinkButton())
        } else {
            HStack {
                Picker(tr("浏览器", "Browser"), selection: $board.browser) {
                    Text(tr("请选择", "Choose")).tag("")
                    ForEach(board.browsers) { choice in
                        Text(verbatim: choice.app + " · " + String(choice.process.pid)).tag(choice.id)
                    }
                }
                if board.reading { ProgressView().controlSize(.small) }
                Button(tr("仅读取网页地址", "Read page URL only")) { board.readBrowser(state: state) }
                    .buttonStyle(LinkButton()).disabled(board.browser.isEmpty || !board.executionAllowed(state))
            }
            Text(tr("只支持所选浏览器唯一窗口中的公开地址。检索时请保持该页面不变。",
                    "Requires one window in the chosen browser. Keep its public page unchanged during search."))
                .font(T.caption).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var terms: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(board.plan.queries.indices, id: \.self) { index in
                HStack {
                    Text("\(index + 1)").font(OB.mono(12, .bold)).frame(width: 18)
                    TextField(tr("这一项的完整关键词", "Exact search terms"), text: $board.plan.queries[index])
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(tr("第 \(index + 1) 项关键词", "Search \(index + 1)"))
                    if board.plan.queries.count > 1 {
                        Button { board.plan.queries.remove(at: index) } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.plain).accessibilityLabel(tr("移除第 \(index + 1) 项", "Remove search \(index + 1)"))
                    }
                }
            }
            HStack {
                Button(tr("＋ 添加查询", "+ Add search")) { board.plan.queries.append("") }
                    .buttonStyle(LinkButton()).disabled(board.plan.queries.count >= SearchPlan.maximum)
                Spacer()
                Text(tr("每项 1–180 字，不能重复或含凭据", "1–180 characters each. No duplicates or credentials."))
                    .font(T.caption).foregroundStyle(OB.ink2)
            }
        }
    }

    private func disclosure(_ host: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tr("仅授权以下只读查询", "Approve only these read-only searches")).font(T.headline)
            ForEach(board.plan.queries.indices, id: \.self) { i in
                Text(verbatim: "\(i + 1). \(host) · \(board.plan.queries[i])")
                    .font(T.body).fixedSize(horizontal: false, vertical: true)
            }
            Text(tr("所列网站会收到这些关键词和网络地址，可能自行留存或转交。应用不会向模型或其他引擎提交，不跟随跳转或结果链接。",
                    "The listed site receives these terms and your network address and may keep or share them. Skydiving won’t send them to a model or another engine, follow redirects or open result links."))
                .font(T.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(OB.card, in: RoundedRectangle(cornerRadius: 10))
    }

    private func results(_ run: SearchRun) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if case .loading(let request) = run.phase {
                HStack(alignment: .top, spacing: 10) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(verbatim: request.term ?? tr("核对站内搜索框", "Checking the site search form")).font(T.headline)
                        Text(verbatim: request.url.absoluteString).font(T.mono).foregroundStyle(OB.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            ForEach(run.hits) { hit in
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: "\(hit.index + 1). \(hit.query)").font(T.label).foregroundStyle(OB.accentText)
                    Text(verbatim: hit.title).font(T.headline)
                    Text(verbatim: hit.excerpt).font(T.body)
                    Text(verbatim: hit.source.absoluteString).font(T.mono).foregroundStyle(OB.ink2)
                }
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(OB.card, in: RoundedRectangle(cornerRadius: 10))
            }
            if run.phase == .review, run.plan.output != .read {
                Text(tr("核对并编辑整份正文", "Review and edit the complete document")).font(T.headline)
                TextEditor(text: $board.draft).font(T.body).frame(minHeight: 210)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(OB.lineStrong))
                    .accessibilityLabel(tr("新文档正文", "New document text"))
                Text(tr("网页摘录可能不准确。仅在 Skydiving 的 Drafts 文件夹新建一个文件，读回核对，不覆盖、不发送。",
                        "Excerpts may be inaccurate. Save one new file in Skydiving’s Drafts folder and verify it by reading it back. No overwrite or sending."))
                    .font(T.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button(run.plan.output == .text ? tr("批准保存一个新 TXT", "Approve one new TXT") :
                        tr("批准保存一个新 Word 文档", "Approve one new Word document")) { board.save(state: state) }
                        .buttonStyle(PrimaryButton()).disabled(!SearchRun.writable(board.draft))
                }
            }
            if run.phase == .saved, let url = board.saved {
                Text(verbatim: url.lastPathComponent).font(T.mono).textSelection(.enabled)
                Button(tr("在访达中显示文件", "Reveal file in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }.buttonStyle(LinkButton())
            }
        }
    }
}

private extension SearchPlan.Destination {
    var caption: String {
        switch self {
        case .undecided: return tr("请选择网站或引擎", "Choose a site or engine")
        case .site: return tr("仅指定网站", "Only the selected site")
        case .baidu: return tr("百度", "Baidu")
        case .bing: return tr("必应", "Bing")
        case .google: return tr("谷歌", "Google")
        }
    }
}
