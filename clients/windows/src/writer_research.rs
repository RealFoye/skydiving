//! Local plan and plain-text preview in the writer. The worker never sees
//! the original request, writer model, draft, saved paths or another lane.
use super::*;
use freefall_windows::{
    desktop::Target,
    research::{self, Output, Plan, Problem as Error, Progress, Report, Source, Stop, Suggestion},
    win::{ax::WinAx, probe},
};
use std::sync::mpsc;
use windows::Win32::{
    System::WinRT::{RO_INIT_MULTITHREADED, RoInitialize, RoUninitialize},
    UI::Controls::EM_SETCUEBANNER,
};

const OPEN_SEARCH: usize = 410;
const BACK: usize = 411;
const SOURCE: usize = 412;
const SITE: usize = 413;
const BAR: usize = 414;
const TERMS: usize = 415;
const OUTPUT: usize = 416;
const SWITCH: usize = 417;
const START: usize = 418;
const CANCEL: usize = 419;
const RESULT: usize = 420;
const NOTE: usize = 421;
const IMPORT: usize = 422;
const EDIT: usize = 423;
const POLICY_NOTE: usize = 424;

const SOURCES: [Option<Source>; 5] = [
    None,
    Some(Source::Site),
    Some(Source::Baidu),
    Some(Source::Bing),
    Some(Source::Google),
];
const OUTPUTS: [Output; 4] = [Output::Preview, Output::Word, Output::Text, Output::Draft];

fn output_label(output: Output) -> &'static str {
    match output {
        Output::Preview => tr("只读预览", "Preview only"),
        Output::Word => tr("一份 Word 草稿", "One Word draft"),
        Output::Text => tr("一份纯文本草稿", "One text draft"),
        Output::Draft => tr("一份可编辑草稿", "One editable draft"),
    }
}
fn issue(err: Error) -> &'static str {
    match err {
        Error::Source => tr(
            "请选定来源。站内检索需公开的 HTTPS 页面，不含登录、参数、片段或私网地址。",
            "Choose a source. Use a public HTTPS page without sign-in, query parameters, fragments or private addresses.",
        ),
        Error::Query => tr(
            "请检查每个关键词，限 120 字。不能重复，不得包含凭据、网址或不可显示字符。",
            "Check the terms. Up to 120 characters each. No duplicates, credentials, URLs or hidden text.",
        ),
        Error::Limit => tr(
            "最多四个主题，每行一个。超限或过大的页面不会继续处理。",
            "Use up to four topics, one per line. Oversized pages cannot be processed.",
        ),
        Error::NoForm => tr(
            "未核验到同站的公开 GET 搜索框。请提供有站内搜索的公开页面。未换站。",
            "No verified same-site GET search box. Provide a public page with site search. Source unchanged.",
        ),
        Error::Ambiguous => tr(
            "发现多个搜索框，未提交关键词。请指定只有一个搜索框的公开页面。",
            "Multiple search boxes. No term was submitted. Choose a public page with a single search form.",
        ),
        Error::Unsafe => tr(
            "地址、表单或响应不满足公开只读条件。已停止，未换站。",
            "The address, form or response failed public read-only checks. Stopped without switching sites.",
        ),
        Error::Network => tr(
            "公开网页请求未完成。已停止，不会自动重试。",
            "The public request did not complete. Stopped without an automatic retry.",
        ),
        Error::Unsupported => tr(
            "只支持未压缩的 UTF-8 静态 HTML。已停止，未创建草稿。",
            "Only uncompressed UTF-8 static HTML is supported. Stopped without creating a draft.",
        ),
        Error::NoEvidence => tr(
            "未核验到含关键词的结果标题和摘要。未生成草稿，请核对来源。",
            "No verifiable result heading and excerpt for this term. Check the source. No draft created.",
        ),
        Error::WrongPage => tr(
            "网页不可读、需验证或不接受此请求。已停止，没有自动登录或跳转。",
            "Unreadable, restricted or unexpected page. Stopped without sign-in or navigation.",
        ),
        Error::Unbound => tr(
            "本次计划、来源或结果已变化。请重新核对。",
            "The plan, source or results changed. Review again.",
        ),
        Error::Timeout => tr(
            "本次检索超时。后续请求已取消。",
            "This search timed out. Pending requests cancelled.",
        ),
        Error::Cancelled => tr(
            "已停止后续请求。已经发出的请求无法撤回。",
            "Stopped pending requests. Requests already sent cannot be recalled.",
        ),
        Error::Unavailable => tr(
            "系统不支持本次安全请求或无法核对来源。请检查公开网址。",
            "The required checks are unavailable. Verify the public address.",
        ),
    }
}

pub(super) fn action(id: usize) -> bool {
    (OPEN_SEARCH..=POLICY_NOTE).contains(&id)
}

thread_local! {
    static ACTIVE:std::cell::RefCell<Option<(isize,Stop)>>=const{std::cell::RefCell::new(None)};
}
pub(super) fn emergency(owner: HWND) {
    ACTIVE.with(|c| {
        if let Some((h, stop)) = c.borrow().as_ref()
            && *h == owner.0 as isize
        {
            stop.cancel();
        }
    });
}

pub(super) fn notice(h: HWND, id: usize, code: u32, lp: LPARAM) -> bool {
    // SAFETY: accept notifications only from our own known controls.
    if !unsafe { GetDlgItem(Some(h), id as i32) }.is_ok_and(|button| button.0 as isize == lp.0) {
        return false;
    }
    if code == BN_CLICKED && matches!(id, CANCEL | BACK) {
        emergency(h);
    }
    (code == BN_CLICKED && matches!(id, OPEN_SEARCH | BAR | START | CANCEL | BACK | IMPORT | EDIT | SWITCH))
        || (code == CBN_SELCHANGE && matches!(id, SOURCE | OUTPUT))
}

pub(super) fn build(
    make: &impl Fn(usize, PCWSTR, &str, u32, usize) -> windows::core::Result<()>,
) -> windows::core::Result<()> {
    let button = |id, s| make(id, w!("BUTTON"), s, WS_TABSTOP.0 | BS_PUSHBUTTON as u32, 1);
    button(OPEN_SEARCH, tr("公开检索", "Public search"))?;
    button(BACK, tr("返回", "Back"))?;
    for id in [SOURCE, OUTPUT] {
        make(
            id,
            w!("COMBOBOX"),
            "",
            (WS_TABSTOP | WS_VSCROLL).0 | CBS_DROPDOWNLIST as u32,
            3,
        )?;
    }
    let field = (WS_TABSTOP | WS_BORDER).0;
    make(SITE, w!("EDIT"), "", field | ES_AUTOHSCROLL as u32, 3)?;
    button(BAR, tr("读取所选网址", "Read address"))?;
    make(
        NOTE,
        w!("STATIC"),
        tr(
            "关键词 · 每行一个，最多四行。按顺序检索，结果仅作摘录。",
            "Search terms · One per line, up to four. Each search returns excerpts only.",
        ),
        0x80,
        0,
    )?;
    let multi = field | WS_VSCROLL.0 | (ES_MULTILINE | ES_AUTOVSCROLL) as u32;
    make(TERMS, w!("EDIT"), "", multi | ES_WANTRETURN as u32, 3)?;
    make(
        POLICY_NOTE,
        w!("STATIC"),
        tr(
            "使用内置公开检索。不会操作浏览器、读取登录状态或使用模型。",
            "Public HTTPS only. No browser control, signed-in session or model.",
        ),
        0x80,
        0,
    )?;
    make(
        SWITCH,
        w!("BUTTON"),
        tr(
            "改用内置公开检索，不使用原浏览器或登录状态",
            "Use public search instead of my browser or signed-in session",
        ),
        WS_TABSTOP.0 | BS_AUTOCHECKBOX as u32,
        1,
    )?;
    button(START, tr("核对检索计划", "Review search"))?;
    button(CANCEL, tr("停止检索", "Stop search"))?;
    make(RESULT, w!("EDIT"), "", multi | ES_READONLY as u32, 3)?;
    button(IMPORT, tr("放入空白草稿", "Use blank draft"))?;
    button(EDIT, tr("编辑计划", "Edit plan"))
}

enum Update {
    Reading(Progress, mpsc::Sender<()>),
    Complete(Result<Report, Error>),
    Address(Option<String>),
}
struct Pending {
    since: Instant,
    stop: Stop,
    rx: mpsc::Receiver<Update>,
    plan: Option<Plan>,
    target: Option<Target>,
    before: String,
}
impl Drop for Pending {
    fn drop(&mut self) {
        self.stop.cancel();
        ACTIVE.with(|cell| {
            cell.replace(None);
        });
    }
}
#[derive(Default)]
pub(super) struct Panel {
    pub(super) open: bool,
    switch: bool,
    locked_source: Option<Source>,
    locked_site: String,
    pending: Option<Pending>,
    results: Option<(Instant, Report)>,
}
impl Panel {
    pub(super) fn cancel(&mut self) {
        self.pending = None;
        self.results = None;
    }
    fn reading(&self) -> bool {
        self.pending.as_ref().is_some_and(|p| p.plan.is_none())
    }
}

fn display_source(h: HWND, items: &[&str], choice: usize) -> bool {
    unsafe {
        SendMessageW(h, CB_RESETCONTENT, None, None);
        for (i, item) in items.iter().enumerate() {
            let item = wide(item);
            if SendMessageW(h, CB_ADDSTRING, None, Some(LPARAM(item.as_ptr() as isize))).0 != i as isize {
                return false;
            }
        }
        SendMessageW(h, CB_SETCURSEL, Some(WPARAM(choice)), None).0 == choice as isize
    }
}
fn selected(h: HWND, len: usize) -> Option<usize> {
    unsafe {
        if SendMessageW(h, CB_GETCOUNT, None, None).0 != len as isize {
            return None;
        }
        usize::try_from(SendMessageW(h, CB_GETCURSEL, None, None).0).ok()
    }
}
fn current(t: &Target) -> bool {
    let raw = probe::raw_window(probe::hwnd(t.window));
    !raw.iconic && desk::identify(raw).as_ref() == Some(t)
}

impl Window {
    pub(super) fn layout_scope(&self, w: i32, bottom: i32, p: i32) {
        let place = |id, x, y, width, height| unsafe {
            let _ = MoveWindow(self.child(id), x, y, width, height, true);
        };
        place(OPEN_SEARCH, p + px(263), px(137), px(124), px(32));
        if !self.scope.open {
            return;
        }
        let row = w - 2 * p;
        place(BACK, w - p - px(211), px(11), px(127), px(32));
        place(SOURCE, p, px(69), row / 2 - px(6), px(190));
        place(OUTPUT, p + row / 2 + px(6), px(69), row / 2 - px(6), px(170));
        place(SITE, p, px(110), row - px(152), px(32));
        place(BAR, w - p - px(143), px(110), px(143), px(32));
        place(NOTE, p, px(149), row, px(36));
        place(TERMS, p, px(188), row, bottom - px(385));
        place(POLICY_NOTE, p, bottom - px(188), row, px(36));
        place(SWITCH, p, bottom - px(151), row, px(30));
        place(RESULT, p, px(70), row, bottom - px(197));
        let y = bottom - px(112);
        for id in [START, IMPORT, CANCEL] {
            place(id, w - p - px(182), y, px(182), px(36));
        }
        place(EDIT, p, y, px(142), px(36));
        place(STATUS, p, bottom - px(68), row, px(61));
    }

    pub(super) fn refresh_scope(&self) {
        let show = |id, on| unsafe {
            let _ = ShowWindow(self.child(id), if on { SW_SHOWNA } else { SW_HIDE });
        };
        let enable = |id, on| unsafe {
            let _ = EnableWindow(self.child(id), on);
        };
        let active = self.scope.open;
        let running = self.scope.pending.is_some();
        let result = self.scope.results.is_some();
        let editing = active && !result && (!running || self.scope.reading());
        show(OPEN_SEARCH, !active && !self.settings && !self.desktop.parallel());
        enable(
            OPEN_SEARCH,
            !self.editor.busy() && !self.desktop.busy() && self.voice.is_none(),
        );
        show(BACK, active);
        if active {
            for &id in WRITING_IDS
                .iter()
                .chain(DESK_IDS)
                .chain(&[QUICK, TALK, STOP, DESK, SETTINGS])
            {
                if id != STATUS {
                    show(id, false);
                }
            }
            set(
                self.child(2),
                tr("公开检索 · 本机核对来源", "Public search · Review sources locally"),
            );
            show(STATUS, true);
        }
        for id in [SOURCE, SITE, BAR, OUTPUT, NOTE, TERMS, POLICY_NOTE] {
            show(id, editing);
            enable(id, !running);
        }
        show(SWITCH, editing && self.scope.switch);
        enable(SWITCH, !running);
        show(START, editing && !running);
        show(CANCEL, active && running);
        show(RESULT, active && !editing);
        show(EDIT, active && result);
        show(IMPORT, active && result && self.output() != Some(Output::Preview));
        if editing {
            let site = self.source() == Some(Source::Site);
            enable(SOURCE, self.scope.locked_source.is_none() && !running);
            enable(SITE, site && !running && self.scope.locked_site.is_empty());
            enable(
                BAR,
                site && !running && self.scope.locked_site.is_empty() && self.selected_browser().is_some(),
            );
        }
    }
    fn source(&self) -> Option<Source> {
        SOURCES
            .get(selected(self.child(SOURCE), SOURCES.len())?)
            .copied()
            .flatten()
    }
    fn output(&self) -> Option<Output> {
        OUTPUTS.get(selected(self.child(OUTPUT), OUTPUTS.len())?).copied()
    }
    fn available_scope(&self) -> bool {
        !self.scope.open
            && !self.settings
            && !self.folded
            && !self.desktop.parallel()
            && !self.desktop.busy()
            && self.voice.is_none()
            && !self.editor.busy()
    }

    pub(super) fn offer_scope(&mut self, line: &str) -> bool {
        let Some(hint) = research::suggest(line) else {
            return false;
        };
        if self.available_scope() {
            self.open_scope(hint);
        }
        true
    }

    fn open_scope(&mut self, hint: Suggestion) {
        let sources = [
            tr("请选择检索来源", "Choose a source"),
            tr("本站 · 公开 HTTPS", "Site · Public HTTPS"),
            tr("百度", "Baidu"),
            tr("必应", "Bing"),
            tr("谷歌", "Google"),
        ];
        let outputs = OUTPUTS.map(output_label);
        if !display_source(
            self.child(SOURCE),
            &sources,
            SOURCES.iter().position(|s| *s == hint.source).unwrap_or(0),
        ) || !display_source(
            self.child(OUTPUT),
            &outputs,
            OUTPUTS.iter().position(|o| *o == hint.output).unwrap_or(0),
        ) {
            self.status(issue(Error::Unavailable));
            return;
        }
        self.clear_results();
        self.clear_mark();
        self.scope.open = true;
        self.scope.switch = hint.browser;
        self.scope.locked_source = hint.source;
        self.scope.locked_site = hint.site.clone();
        unsafe {
            SendMessageW(self.child(SWITCH), BM_SETCHECK, Some(WPARAM(0)), None);
            SendMessageW(self.child(PICTURE), BM_SETCHECK, Some(WPARAM(0)), None);
            let cue = wide(tr(
                "公开页面，如 https://学校域名/",
                "Public page, e.g. https://school.edu/",
            ));
            SendMessageW(
                self.child(SITE),
                EM_SETCUEBANNER,
                Some(WPARAM(1)),
                Some(LPARAM(cue.as_ptr() as isize)),
            );
        }
        set(
            self.child(SITE),
            hint.source.and_then(Source::fixed).unwrap_or(&hint.site),
        );
        set(self.child(TERMS), &hint.queries.join("\r\n"));
        set(self.child(RESULT), "");
        self.layout();
        self.refresh();
        self.status(if hint.clarify {
            tr(
                "指令含歧义或其他操作。请仅填写公开检索词，不会执行其余指令。",
                "The request is ambiguous. Enter public terms only. Other actions will not run.",
            )
        } else if self.scope.switch {
            tr(
                "这里不能使用你指定的浏览器、原窗口或登录状态。若愿改用公开检索，请勾选确认。",
                "This panel cannot use your browser, window or sign-in. Check the box to opt into public search.",
            )
        } else {
            tr(
                "尚未联网。请核对来源、每行关键词和输出方式。",
                "Nothing sent. Review the source, terms and output.",
            )
        });
        unsafe {
            let _ = SetFocus(Some(self.child(TERMS)));
        }
    }

    fn plan(&self) -> Result<Plan, Error> {
        let source = self.source().ok_or(Error::Source)?;
        let output = self.output().ok_or(Error::Unbound)?;
        if self.scope.switch && unsafe { SendMessageW(self.child(SWITCH), BM_GETCHECK, None, None).0 } != 1 {
            return Err(Error::Unbound);
        }
        let queries = text(self.child(TERMS))
            .lines()
            .map(str::trim)
            .filter(|q| !q.is_empty())
            .map(str::to_owned)
            .collect();
        let site = text(self.child(SITE));
        if self.scope.locked_source.is_some_and(|locked| locked != source)
            || (!self.scope.locked_site.is_empty() && self.scope.locked_site != site)
            || source.fixed().is_some_and(|url| url != site)
        {
            return Err(Error::Unbound);
        }
        Plan::new(source, site.trim(), queries, output)
    }
    fn blank_draft(&self) -> bool {
        !self.editor.busy()
            && !self.editor.needs_review()
            && unsafe { GetWindowTextLengthW(self.child(BODY)) } == 0
            && text(self.child(BODY)).is_empty()
    }
    fn plan_prompt(&self, plan: &Plan) -> String {
        let numbered = plan
            .queries()
            .iter()
            .enumerate()
            .map(|(i, q)| format!("{}. {q}", i + 1))
            .collect::<Vec<_>>()
            .join("\n");
        let disclosure = tr(
            "确认使用内置只读检索？该站会收到你的网络地址和上述关键词。站内检索先打开公开页，核对唯一同站 GET 搜索框后逐项发送。只提取静态标题与摘要，网页内容未经事实核实。\n\n不使用浏览器登录状态或模型，不自动保存或发送草稿。请保持本窗在前台。按 Esc 或停止可取消后续请求，已发送的请求无法收回。",
            "Use public read-only search? The site receives your network address and these terms. Site search first checks for a single same-origin GET form. Terms are sent in order. Static headings and excerpts are not fact-checked.\n\nNo browser sign-in, model, automatic save or draft sharing. Keep this panel in front. Esc or Stop cancels pending requests. Sent requests cannot be recalled.",
        );
        format!(
            "{}\n{}\n\n{numbered}\n\n{disclosure}",
            plan.destination(),
            output_label(plan.output())
        )
    }

    fn submit_scope(&mut self) {
        let plan = match self.plan() {
            Ok(plan) => plan,
            Err(Error::Unbound) if self.scope.switch => {
                self.status(tr(
                    "若同意改用内置公开检索，请勾选后再核对。",
                    "To use public search, check the box and review again.",
                ));
                return;
            }
            Err(e) => {
                self.status(issue(e));
                return;
            }
        };
        if plan.output() != Output::Preview && !self.blank_draft() {
            self.status(tr(
                "已有正文或上次写入待核对。请先保存并清空，或选择只读预览。",
                "A draft or unverified save exists. Save and clear it first, or choose Preview only.",
            ));
            return;
        }
        let stamp = APP_FOCUS_CHANGES.get();
        if !ask(self.h, &self.plan_prompt(&plan)) {
            self.status(tr(
                "未开始，未向网站发出请求。",
                "Cancelled before requesting any site.",
            ));
            return;
        }
        if self.plan().as_ref() != Ok(&plan)
            || APP_FOCUS_CHANGES.get() != stamp
            || unsafe { GetForegroundWindow() } != self.h
            || (plan.output() != Output::Preview && !self.blank_draft())
        {
            self.status(issue(Error::Unbound));
            return;
        }
        self.start_scope(Some(plan), None);
    }

    fn read_selected_site(&mut self) {
        if self.source() != Some(Source::Site) || !self.scope.locked_site.is_empty() {
            return;
        }
        let Some(t) = self.selected_browser() else {
            self.status(issue(Error::Source));
            return;
        };
        let before = text(self.child(SITE));
        let stamp = APP_FOCUS_CHANGES.get();
        if !ask(
            self.h,
            &format!(
                "{} · {}\n\n{}",
                t.image,
                t.title,
                tr(
                    "只在本机检查这个窗口的浏览器地址栏？地址可含隐私，含参数的地址会被拒绝。仅用核验到的 HTTPS 域名替换站点栏，仍需你确认才会联网。",
                    "Check this browser’s address bar locally? Addresses may be private. We reject query strings. Only a verified HTTPS origin will replace the site field. A separate review is required before network access."
                )
            ),
        ) {
            return;
        }
        if self.selected_browser() != Some(t.clone())
            || text(self.child(SITE)) != before
            || APP_FOCUS_CHANGES.get() != stamp
            || unsafe { GetForegroundWindow() } != self.h
            || !current(&t)
        {
            self.status(issue(Error::Unbound));
            return;
        }
        self.start_scope(None, Some(t));
    }

    fn start_scope(&mut self, plan: Option<Plan>, target: Option<Target>) {
        if !self.scope.open
            || self.scope.pending.is_some()
            || self.scope.results.is_some()
            || self.desktop.busy()
            || self.voice.is_some()
            || self.editor.busy()
            || plan.is_some() == target.is_some()
        {
            return;
        }
        let (tx, rx) = mpsc::channel();
        let stop = Stop::default();
        let pending = Pending {
            stop: stop.clone(),
            since: Instant::now(),
            rx,
            plan: plan.clone(),
            target: target.clone(),
            before: text(self.child(SITE)),
        };
        let zh = tr("zh", "en") == "zh";
        let owner = self.h.0 as isize;
        ACTIVE.with(|c| {
            c.replace(Some((owner, stop.clone())));
        });
        self.scope.pending = Some(pending);
        self.refresh();
        set(self.child(RESULT), "");
        self.status(if target.is_some() {
            tr(
                "仅在本机核对所选浏览器的地址栏…",
                "Checking the selected address bar locally…",
            )
        } else {
            tr(
                "正在按计划逐项检索。只读摘录可能有误，按 Esc 可停止。",
                "Searching in order. Excerpts may be inaccurate. Press Esc to stop.",
            )
        });
        if std::thread::Builder::new()
            .name("public-search".into())
            .spawn(move || {
                let active = || !stop.cancelled() && unsafe { GetForegroundWindow().0 as isize == owner };
                if !active() {
                    stop.cancel();
                    return;
                }
                let outcome = if let Some(plan) = plan {
                    Update::Complete(plan.search(&stop, zh, |event| {
                        // Let the UI display and acknowledge this exact
                        // step before a DNS lookup or the following query.
                        let (seen, receipt) = mpsc::channel();
                        if !active()
                            || tx.send(Update::Reading(event, seen)).is_err()
                            || receipt.recv_timeout(Duration::from_secs(3)).is_err()
                            || !active()
                        {
                            stop.cancel();
                        }
                    }))
                } else if let Some(t) = target {
                    // SAFETY: this read-only worker owns its MTA and every
                    // UIA object drops on the same thread before teardown.
                    let origin = unsafe {
                        if RoInitialize(RO_INIT_MULTITHREADED).is_ok() {
                            let value = WinAx::single().ok().and_then(|ax| ax.selected_site(&t, active));
                            RoUninitialize();
                            value
                        } else {
                            None
                        }
                    };
                    Update::Address(origin)
                } else {
                    return;
                };
                if active() {
                    let _ = tx.send(outcome);
                } else {
                    stop.cancel();
                }
            })
            .is_err()
        {
            self.scope.cancel();
            self.refresh();
            self.status(issue(Error::Unavailable));
        }
    }

    pub(super) fn cancel_scope(&mut self) {
        if !self.scope.open {
            return;
        }
        if self.scope.pending.is_some() {
            self.scope.cancel();
            set(self.child(RESULT), "");
            self.refresh();
            self.status(issue(Error::Cancelled));
        } else {
            self.close_scope();
        }
    }
    pub(super) fn close_scope(&mut self) {
        self.scope.cancel();
        self.scope = Panel::default();
        for id in [TERMS, SITE, RESULT] {
            set(self.child(id), "");
        }
        unsafe {
            SendMessageW(self.child(SWITCH), BM_SETCHECK, Some(WPARAM(0)), None);
        }
        self.page(false);
        self.layout();
        self.status(tr(
            "已关闭公开检索，临时摘录已清除。",
            "Public search closed. Temporary excerpts cleared.",
        ));
    }
    fn fail_scope(&mut self, e: Error) {
        self.scope.cancel();
        set(self.child(RESULT), "");
        self.refresh();
        self.status(issue(e));
    }

    pub(super) fn collect_scope(&mut self) {
        if !self.scope.open {
            return;
        }
        if self
            .scope
            .results
            .as_ref()
            .is_some_and(|(at, _)| at.elapsed() >= Duration::from_secs(300))
        {
            self.fail_scope(Error::Timeout);
            return;
        }
        let Some(pending) = &self.scope.pending else {
            return;
        };
        if self.folded || pending.stop.cancelled() || unsafe { GetForegroundWindow() } != self.h {
            self.fail_scope(Error::Cancelled);
            return;
        }
        if pending.since.elapsed()
            >= if pending.plan.is_some() {
                research::BUDGET
            } else {
                Duration::from_secs(10)
            }
        {
            self.fail_scope(Error::Timeout);
            return;
        }
        if pending.before != text(self.child(SITE))
            || pending.plan.as_ref().is_some_and(|p| self.plan().as_ref() != Ok(p))
        {
            self.fail_scope(Error::Unbound);
            return;
        }
        let update = match pending.rx.try_recv() {
            Ok(msg) => msg,
            Err(mpsc::TryRecvError::Empty) => return,
            Err(mpsc::TryRecvError::Disconnected) => {
                self.fail_scope(Error::Unavailable);
                return;
            }
        };
        match update {
            Update::Reading(ev, seen) if pending.plan.is_some() => {
                let line = match ev {
                    Progress::Opening(i, url) => {
                        if i == 0 {
                            format!("{}  {url}", tr("核对站内搜索框", "Checking site search"))
                        } else {
                            format!("{} {i}  {url}", tr("公开检索", "Public search"))
                        }
                    }
                    Progress::Checked(section) => section,
                };
                // Newest status first while running. The final report
                // always uses the original, reviewed query order.
                let content = format!("{line}\r\n\r\n{}", text(self.child(RESULT)));
                let view = self.child(RESULT);
                if !set(view, &content) || text(view) != content || !unsafe { IsWindowVisible(view).as_bool() } {
                    self.fail_scope(Error::Unbound);
                    return;
                }
                unsafe {
                    let _ = UpdateWindow(view);
                }
                if pending.stop.cancelled() || unsafe { GetForegroundWindow() } != self.h || seen.send(()).is_err() {
                    self.fail_scope(Error::Cancelled);
                }
            }
            Update::Complete(outcome) if pending.plan.is_some() => {
                let result = outcome.and_then(|report| {
                    if !pending.plan.as_ref().is_some_and(|plan| report.belongs(plan)) {
                        return Err(Error::Unbound);
                    }
                    let body = report.render(tr("zh", "en") == "zh")?;
                    if !set(self.child(RESULT), &body) || text(self.child(RESULT)) != body {
                        return Err(Error::Unbound);
                    }
                    Ok(report)
                });
                match result {
                    Ok(report) => {
                        self.scope.pending = None;
                        self.scope.results = Some((Instant::now(), report));
                        self.refresh();
                        self.status(tr("全部主题均已找到相关静态摘录。内容未经核实，预览保留五分钟。尚未保存。","All terms have matching static excerpts. Verify the content. Preview expires in five minutes. Nothing saved."));
                    }
                    Err(e) => self.fail_scope(e),
                }
            }
            Update::Address(raw) if pending.target.is_some() => {
                let valid = pending
                    .target
                    .as_ref()
                    .is_some_and(|t| self.selected_browser().as_ref() == Some(t) && current(t));
                self.scope.pending = None;
                if valid
                    && let Some(origin) = raw
                    && self.source() == Some(Source::Site)
                {
                    set(self.child(SITE), &origin);
                    self.status(tr(
                        "已在本机核对地址栏。请确认域名是否为目标官网。尚未向网站发送内容。",
                        "Address checked locally. Verify this is the intended official domain. Nothing sent.",
                    ));
                } else {
                    self.status(tr(
                        "不能可靠核对唯一的公开网址。请在上方自行填写 HTTPS 站点。",
                        "Could not verify a unique public origin. Enter the HTTPS page above.",
                    ));
                }
                self.refresh();
            }
            _ => self.fail_scope(Error::Unbound),
        }
    }

    fn fill_blank(&mut self, body: &str) -> bool {
        if !self.blank_draft() || !document::valid_text(body) {
            return false;
        }
        let edit = self.child(BODY);
        if !set(edit, body) || text(edit) != body {
            // We checked that this field was empty immediately before
            // writing. Never leave a truncated result in an editable draft.
            set(edit, "");
            return false;
        }
        self.last_body = body.to_owned();
        true
    }
    fn import_scope(&mut self) {
        let Ok(plan) = self.plan() else {
            self.fail_scope(Error::Unbound);
            return;
        };
        let Some((since, report)) = &self.scope.results else {
            return;
        };
        if since.elapsed() >= Duration::from_secs(300) || unsafe { GetForegroundWindow() } != self.h {
            self.fail_scope(Error::Unbound);
            return;
        }
        let body = match report.reviewed_draft(&plan, &text(self.child(RESULT)), tr("zh", "en") == "zh") {
            Ok(body) => body,
            Err(e) => {
                self.fail_scope(e);
                return;
            }
        };
        if !self.fill_blank(&body) {
            self.status(tr(
                "未能确认空白稿或完整正文，未保存。",
                "Could not verify the blank draft or complete text. Nothing saved.",
            ));
            return;
        }
        self.close_scope();
        if self.desktop.open {
            self.change_panel();
        }
        self.refresh();
        self.status(match plan.output() {
            Output::Word => tr(
                "一份可编辑草稿已就绪。核对来源和内容后，点「存为 Word」另存。尚未写文件。",
                "One editable draft. Review sources and content, then choose Save Word. No file written.",
            ),
            Output::Text => tr(
                "一份可编辑草稿已就绪。请核对后点「存为 TXT」。尚未写文件。",
                "One editable draft. Review it, then choose Save TXT. No file written.",
            ),
            _ => tr(
                "请核对并编辑这份检索摘录，然后选择新建 Word 或纯文本文件。",
                "Review and edit these excerpts, then create a new Word or text file.",
            ),
        });
        unsafe {
            let _ = SetFocus(Some(self.child(BODY)));
        }
    }

    pub(super) fn scope_action(&mut self, id: usize) {
        if id == OPEN_SEARCH && self.available_scope() {
            if !self.offer_scope(&text(self.child(REQUEST))) {
                self.open_scope(Suggestion {
                    source: None,
                    site: String::new(),
                    queries: Vec::new(),
                    output: Output::Preview,
                    browser: false,
                    clarify: false,
                });
            }
            return;
        }
        if !self.scope.open {
            return;
        }
        if id == BACK {
            self.close_scope();
            return;
        }
        if self.scope.pending.is_some() {
            if id == CANCEL {
                self.cancel_scope();
            }
            return;
        }
        if self.scope.results.is_some() {
            match id {
                IMPORT => self.import_scope(),
                EDIT => {
                    self.scope.results = None;
                    set(self.child(RESULT), "");
                    self.refresh();
                    self.status(tr("请重新核对。尚未发出新请求。", "Review again. No new request sent."));
                }
                _ => {}
            }
            return;
        }
        match id {
            SOURCE if self.scope.locked_source.is_none() => {
                set(self.child(SITE), self.source().and_then(Source::fixed).unwrap_or(""));
                self.refresh_scope();
            }
            START => self.submit_scope(),
            BAR => self.read_selected_site(),
            _ => {}
        }
    }

    /// Only our hidden controls and local strings. No handle enumeration,
    /// user prompt, address-bar lookup, worker, DNS, service or file dialog.
    pub(super) fn check_scope(&mut self) -> Result<(), ()> {
        let before = text(self.child(REQUEST));
        let existing = text(self.child(BODY));
        let prior = self.last_body.clone();
        if !self.offer_scope("用百度搜甲写到一个新的 Word 再搜乙也写进去")
            || !self.scope.open
            || self.scope.pending.is_some()
        {
            return Err(());
        }
        let plan = self.plan().map_err(|_| ())?;
        let prompt = self.plan_prompt(&plan);
        if plan.queries() != ["甲", "乙"]
            || plan.output() != Output::Word
            || plan.destination() != "https://www.baidu.com/s"
            || !prompt.contains("1. 甲\n2. 乙")
            || prompt.contains("再搜")
            || !text(self.child(RESULT)).is_empty()
        {
            return Err(());
        }
        let stop = Stop::default();
        ACTIVE.with(|c| {
            c.replace(Some((self.h.0 as isize, stop.clone())));
        });
        let (_tx, rx) = mpsc::channel();
        self.scope.pending = Some(Pending {
            stop: stop.clone(),
            since: Instant::now(),
            rx,
            plan: Some(plan),
            target: None,
            before: String::new(),
        });
        self.refresh();
        unsafe {
            SendMessageW(
                self.h,
                WM_COMMAND,
                Some(WPARAM(CANCEL)),
                Some(LPARAM(self.child(CANCEL).0 as isize)),
            );
        }
        if !stop.cancelled() {
            return Err(());
        }
        self.scope_action(CANCEL);
        self.scope_action(BACK);
        if self.scope.open || self.scope.pending.is_some() || text(self.child(BODY)) != existing {
            return Err(());
        }
        if !self.offer_scope("用 Chrome 在当前网站搜索甲和乙，写成一份报告") || self.plan().is_ok() {
            return Err(());
        }
        set(self.child(SITE), "https://school.edu.cn/");
        if self.plan().is_ok() {
            return Err(());
        }
        unsafe {
            SendMessageW(self.child(SWITCH), BM_SETCHECK, Some(WPARAM(1)), None);
        }
        if self.plan().map_err(|_| ())?.queries() != ["甲", "乙"] {
            return Err(());
        }
        self.close_scope();
        if !self.offer_scope("在学校官网搜某关键词")
            || self.output() != Some(Output::Preview)
            || self.source() != Some(Source::Site)
            || self.plan().is_ok()
        {
            return Err(());
        }
        self.close_scope();
        if !self.offer_scope("在 https://school.edu.cn/ 站内搜索校历") || self.plan().is_err() {
            return Err(());
        }
        set(self.child(SITE), "https://other.edu.cn/");
        if self.plan().is_ok() {
            return Err(());
        }
        unsafe {
            SendMessageW(self.child(SOURCE), CB_SETCURSEL, Some(WPARAM(2)), None);
        }
        set(self.child(SITE), "https://www.baidu.com/s");
        if self.plan().is_ok() {
            return Err(());
        }
        self.close_scope();
        set(self.child(BODY), "keep");
        if self.fill_blank("new") || text(self.child(BODY)) != "keep" {
            return Err(());
        }
        set(self.child(BODY), "");
        if !self.fill_blank("甲\r\n乙") || self.fill_blank("again") || text(self.child(BODY)) != "甲\r\n乙" {
            return Err(());
        }
        set(self.child(BODY), &existing);
        self.last_body = prior;
        self.refresh();
        if text(self.child(REQUEST)) != before || !text(self.child(TERMS)).is_empty() || self.scope.open {
            return Err(());
        }
        Ok(())
    }
}
