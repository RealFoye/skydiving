import AppKit
import Combine
import FreefallClient
import FreefallCore

extension AppState {
    var canOpenSearch: Bool {
        searchBoard == nil && laneBoard == nil && forcedMode == nil && !listening && !transcribing &&
        !live && !wantsLive && !localBusy && !writeLocked && !activeDesktopTask && pendingText.isEmpty &&
        pendingCorrection == nil && !insertPending && !recordingShortcut && session?.busy != true &&
        overlay.model.confirm == nil && demo != .running
    }
}

/// One visible, local search run. The plan and results belong only to this
/// panel. They never enter the assistant, its history or a second draft.
final class SearchBoard: ObservableObject {
    typealias Fetch = (SearchRun.Request, @escaping () -> Bool, @escaping () -> Bool,
                       @escaping (SearchResponse?) -> Void) -> () -> Void
    typealias Watch = (@escaping () -> Void) -> (() -> Void)?
    typealias Save = (String, Bool, UUID, () throws -> Void) throws -> URL

    let intent: SearchIntent
    let resumeSession: Bool
    @Published var plan: SearchPlan
    @Published var chosePublic = false
    @Published var draft = ""
    @Published var browser = ""
    @Published private(set) var browsers: [BrowserSource] = []
    @Published private(set) var selectedPage: BrowserPage?
    @Published private(set) var reading = false
    @Published private(set) var run: SearchRun? { didSet { changed() } }
    @Published private(set) var saved: URL?
    @Published private(set) var issue: String?
    var changed: () -> Void = {}
    private var stopRequest: (() -> Void)?
    private var stopWatch: (() -> Void)?
    private var epoch = UUID()
    private var consentScope: CaptureMode?
    private var sharedApp: String?
    private var activeMode: InputMode?

    // Offline tests replace these three system boundaries with inert closures.
    var fetch: Fetch = { request, allowed, check, done in
        let transfer = SearchHTTP(request: request)
        transfer.start(permitted: allowed, checkSource: check, done: done)
        return transfer.cancel
    }
    var watch: Watch = { stop in
        let tap = UserInputTap(clock: SessionClock())
        tap.onDecision = { decision, _ in if decision == .killAll { stop() } }
        guard tap.start() else { return nil }
        return tap.stop
    }
    var saveNew: Save = NativeDocument.saveNew(body:plain:review:claim:)

    init(_ intent: SearchIntent, resumeSession: Bool) {
        self.intent = intent
        plan = intent.plan
        self.resumeSession = resumeSession
    }

    var editing: Bool { run == nil }
    var busy: Bool {
        guard let run else { return reading }
        switch run.phase {
        case .loading, .ready, .writing: return true
        default: return false
        }
    }
    var notice: String {
        guard let run else { return reading ? tr("正在核对地址", "Checking URL") : tr("核对检索范围", "Review search scope") }
        switch run.phase {
        case .ready, .loading: return tr("已核对 \(run.hits.count)/\(run.plan.queries.count) 项", "\(run.hits.count)/\(run.plan.queries.count) verified")
        case .review: return run.plan.output == .read ? tr("查看检索结果", "View results") : tr("核对整份草稿", "Review draft")
        case .writing: return tr("正在写入", "Saving")
        case .saved: return tr("已保存并核对", "Saved and verified")
        case .failed: return tr("检索或写入未完成", "Search or save incomplete")
        case .cancelled: return tr("已停止", "Stopped")
        }
    }
    var ready: Bool {
        editing && !reading && intent.permits(plan, chosePublic: chosePublic) &&
        (selectedPage == nil || selectedPage?.url.absoluteString == plan.site && selectedPage?.source.id == browser)
    }

    func listBrowsers(state: AppState) {
        guard editing, !reading, plan.destination == .site, !intent.fixedSite else { return }
        issue = nil
        browser = ""  // never implicitly select the first browser
        browsers = BrowserSource.choices().filter {
            state.captureMode != .app || state.sharedApp?.localizedCaseInsensitiveCompare($0.app) == .orderedSame
        }
        if browsers.isEmpty {
            issue = tr("没有范围内的受支持浏览器。也可手动填写公开的 HTTPS 地址。",
                       "No supported browser in scope. You can enter the public HTTPS address yourself.")
        }
    }

    func clearBrowser() {
        guard editing, !intent.fixedSite else { return }
        epoch = UUID()
        if selectedPage != nil { plan.site = "" }
        selectedPage = nil
        browser = ""
        browsers = []
        reading = false
        issue = nil
    }

    func readBrowser(state: AppState) {
        guard executionAllowed(state), editing, !reading, plan.destination == .site, !intent.fixedSite,
              let selected = browsers.first(where: { $0.id == browser }),
              state.captureMode != .app || state.sharedApp?.localizedCaseInsensitiveCompare(selected.app) == .orderedSame else { return }
        let ticket = UUID()
        epoch = ticket
        issue = nil
        reading = true
        changed()
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak state] in
            let page = selected.read()
            DispatchQueue.main.async { [weak self, weak state] in
                guard let self, let state, self.epoch == ticket, state.searchBoard === self else { return }
                self.reading = false
                self.changed()
                guard let page, self.plan.destination == .site, self.browser == selected.id else {
                    self.issue = tr("无法核对唯一浏览器窗口的公开地址。请手动填入不含参数的 HTTPS 网页。",
                                    "Couldn’t verify one browser window. Enter a public HTTPS page without query parameters.")
                    return
                }
                self.selectedPage = page
                self.plan.site = page.url.absoluteString
            }
        }
    }

    func executionAllowed(_ state: AppState) -> Bool {
        state.searchBoard === self && state.laneBoard == nil && state.session == nil && !state.quietSessions &&
        (state.effectiveMode == .background || state.effectiveMode == .drive && state.driveConsent) &&
        state.forcedMode == nil && state.demo != .running && !state.localBusy && !state.listening && !state.transcribing &&
        !state.live && !state.writeLocked && !state.activeDesktopTask && state.pendingText.isEmpty && state.disclosureAccepted
    }

    private func stillApproved(_ state: AppState) -> Bool {
        guard executionAllowed(state), let run, run.plan.identical(to: plan),
              intent.permits(plan, chosePublic: chosePublic), state.captureMode == consentScope,
              state.sharedApp == sharedApp, state.effectiveMode == activeMode else { return false }
        if let page = selectedPage {
            return page.url.absoluteString == plan.site && page.source.id == browser &&
                (consentScope != .app || sharedApp?.localizedCaseInsensitiveCompare(page.source.app) == .orderedSame)
        }
        return true
    }

    func outputIssue(_ state: AppState) -> String? {
        guard plan.output != .read, executionAllowed(state) else { return nil }
        let app = plan.output == .text ? NativeDocument.textApp : NativeDocument.wordApp
        return state.localDenial(for: app, search: self)
    }

    func start(state: AppState) {
        guard ready, state.searchBoard === self else { return }
        guard state.disclosureAccepted else { state.showDisclosure(); return }
        guard executionAllowed(state), let approved = SearchRun(authorising: plan, intent: intent, chosePublic: chosePublic) else {
            issue = tr("仅可预览。请结束其他任务并选择后台模式或已授权的接管模式。",
                       "Preview only. Finish other tasks and select Background or authorised Take over.")
            return
        }
        if let why = outputIssue(state) { issue = why; return }
        guard let release = watch({ [weak self] in self?.cancel() }) else {
            issue = tr("无法监听紧急停止键，未发送检索请求。", "The emergency stop shortcut is unavailable. No search was sent.")
            return
        }
        stopWatch = release
        consentScope = state.captureMode
        sharedApp = state.sharedApp
        activeMode = state.effectiveMode
        issue = nil
        epoch = UUID()
        run = approved
        advance(state: state)
    }

    private func advance(state: AppState) {
        guard stillApproved(state), let request = run?.next(current: plan) else { cancel(); return }
        let ticket = epoch
        let page = selectedPage
        let allowed: () -> Bool = { [weak self, weak state] in
            guard let self, let state, self.epoch == ticket, self.run?.phase == .loading(request) else { return false }
            return self.stillApproved(state)
        }
        let stop = fetch(request, allowed, { page?.stillCurrent() ?? true }) { [weak self, weak state] reply in
            guard let self, let state, self.epoch == ticket, self.run?.phase == .loading(request),
                  let snapshot = self.run else { return }
            self.stopRequest = nil
            guard allowed() else { self.cancel(); return }
            DispatchQueue.global(qos: .userInitiated).async { [weak self, weak state] in
                var checked = snapshot
                let currentPage = page?.stillCurrent() ?? true
                checked.finish(request, response: currentPage ? reply : nil, current: snapshot.plan)
                let result = checked
                DispatchQueue.main.async { [weak self, weak state] in
                    guard let self, let state, self.epoch == ticket, self.run?.phase == .loading(request) else { return }
                    guard allowed() else { self.cancel(); return }
                    self.run = result
                    switch result.phase {
                    case .ready: self.advance(state: state)
                    case .review:
                        self.draft = result.initialDraft ?? ""
                        if result.plan.output == .read { self.release() }
                    case .failed(let failure):
                        self.issue = Self.explain(failure)
                        self.release()
                    default: self.cancel()
                    }
                }
            }
        }
        if allowed() { stopRequest = stop } else { stop() }
    }

    static func explain(_ failure: SearchRun.Failure) -> String {
        switch failure {
        case .form: return tr("未找到唯一、同站的公开搜索表单。未发送关键词，也未改用其他引擎。",
                              "No single public same-site search form. No terms were sent or redirected to another engine.")
        case .result: return tr("页面没有可核对的匹配标题和摘要。后续查询已停止，未写入文档。",
                                "Could not verify a matching title and excerpt. Remaining searches stopped. No document was written.")
        case .request: return tr("页面或连接无法核实。未继续或重试。仅支持无跳转的公开 UTF-8 HTML 页面。",
                                 "Couldn’t verify the page or connection. No retry. Only public UTF-8 HTML without redirects is supported.")
        case .document: return tr("无法核对文件，请先检查 Drafts 文件夹。未重试。",
                                  "Couldn’t verify the file. Check the Drafts folder before trying again. No retry was made.")
        case .changed: return tr("目标或核对内容已变化，已停止。", "The target or approved details changed. Stopped.")
        }
    }

    func save(state: AppState) {
        guard stillApproved(state), let result = run, result.phase == .review, result.plan.output != .read else { return }
        let plain = result.plan.output == .text
        let app = plain ? NativeDocument.textApp : NativeDocument.wordApp
        if let problem = state.localDenial(for: app, search: self) { issue = problem; return }
        guard let document = run?.claim(body: draft, current: plan) else { return }
        do {
            let url = try saveNew(document.body, plain, document.id) {
                guard self.run?.phase == .writing(document.id), self.stillApproved(state),
                      self.draft.utf8.elementsEqual(document.body.utf8), state.localDenial(for: app, search: self) == nil
                else { throw NativeDocument.Problem.changed }
            }
            guard run?.phase == .writing(document.id) else { return }
            saved = url
            issue = nil
            run?.finishDocument(id: document.id, verified: true)
        } catch {
            guard run?.phase == .writing(document.id) else { return }
            run?.finishDocument(id: document.id, verified: false)
            issue = Self.explain(.document)
        }
        release()
    }

    func cancel() {
        epoch = UUID()
        if reading { reading = false; changed() }
        if case .writing = run?.phase { issue = Self.explain(.document) }
        run?.cancel()
        release()
    }

    private func release() {
        stopRequest?()
        stopRequest = nil
        stopWatch?()
        stopWatch = nil
    }
}
