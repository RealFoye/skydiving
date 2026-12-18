//! Win32 controls for two or three manually reviewed, separate tasks.
//! Switching cards never authorizes a pending step, nor is the next card
//! selected automatically. Only the shared disclosure is modal, before work.
use super::*;
use windows::Win32::UI::{Controls::EM_SETCUEBANNER, Input::KeyboardAndMouse::GetFocus};

const TOGGLE: usize = 300;
const SENTENCE: usize = 301;
const SPLIT: usize = 302;
const RELOAD: usize = 303;
const START: usize = 304;
const NOTE: usize = 305;
const DETAIL: usize = 306;
const YES: usize = 307;
const NO: usize = 308;
const ALL: usize = 309;
const RESET: usize = 310;
const PICK: usize = 320;
const GOAL: usize = 330;
const CHECK: usize = 340;
const LABEL: usize = 350;
const STATE: usize = 360;
const VIEW: usize = 370;
const PAUSE: usize = 380;
const HALT: usize = 390;

pub(in super::super::super) fn actions(id: usize) -> bool {
    (TOGGLE..HALT + MAX).contains(&id)
}
pub(in super::super::super) fn color(id: usize) -> Option<COLORREF> {
    COLORS.get(id.checked_sub(LABEL)?).copied()
}

/// Keep the version current at click time, not whichever one is current
/// when the message loop subsequently processes this posted notification.
pub(in super::super::super) fn notification(h: HWND, id: usize, code: u32, source: LPARAM) -> Option<isize> {
    // SAFETY: use the actual child, never trust a handle from an outside message.
    unsafe {
        let button = GetDlgItem(Some(h), id as i32).ok()?;
        if button.0 as isize != source.0 {
            return None;
        }
        if code == BN_CLICKED && id == ALL {
            emergency(h);
        }
        if code == BN_CLICKED && matches!(id, YES | NO) {
            return (GetFocus() == button && IsWindowEnabled(button).as_bool())
                .then(|| GetWindowLongPtrW(button, GWLP_USERDATA));
        }
        (code == BN_CLICKED
            || (code == EN_CHANGE && (GOAL..GOAL + MAX).contains(&id))
            || (code == CBN_SELCHANGE && (PICK..PICK + MAX).contains(&id)))
        .then_some(0)
    }
}

pub(in super::super::super) fn build(
    make: &impl Fn(usize, PCWSTR, &str, u32, usize) -> windows::core::Result<()>,
) -> windows::core::Result<()> {
    let button = |id, s| make(id, w!("BUTTON"), s, WS_TABSTOP.0 | BS_PUSHBUTTON as u32, 1);
    let field = (WS_TABSTOP | WS_BORDER).0;
    button(TOGGLE, tr("并行窗口", "Parallel"))?;
    make(SENTENCE, w!("EDIT"), "", field | ES_AUTOHSCROLL as u32, 3)?;
    button(SPLIT, tr("拆分", "Split"))?;
    button(RELOAD, tr("刷新窗口", "Refresh"))?;
    for i in 0..MAX {
        make(LABEL + i, w!("STATIC"), "", 0x4080, 1)?; // SS_ENDELLIPSIS | SS_NOPREFIX
        make(
            PICK + i,
            w!("COMBOBOX"),
            "",
            (WS_TABSTOP | WS_VSCROLL).0 | CBS_DROPDOWNLIST as u32,
            3,
        )?;
        make(GOAL + i, w!("EDIT"), "", field | ES_AUTOHSCROLL as u32, 3)?;
        make(
            CHECK + i,
            w!("BUTTON"),
            tr("已核对", "Checked"),
            WS_TABSTOP.0 | BS_AUTOCHECKBOX as u32,
            1,
        )?;
        make(STATE + i, w!("STATIC"), "", 0x4080, 0)?;
        button(VIEW + i, tr("查看", "View"))?;
        button(PAUSE + i, tr("暂停", "Pause"))?;
        button(HALT + i, tr("停止", "Stop"))?;
    }
    make(
        NOTE,
        w!("STATIC"),
        tr(
            "后台控件 · 逐步确认 · 切离主窗即停",
            "Controls only · Review each step · Keep this window active",
        ),
        0x80,
        0,
    )?;
    button(START, tr("核对并开始", "Review and start"))?;
    make(
        DETAIL,
        w!("EDIT"),
        "",
        field | WS_VSCROLL.0 | (ES_MULTILINE | ES_READONLY | ES_AUTOVSCROLL) as u32,
        3,
    )?;
    button(NO, tr("拒绝", "Deny"))?;
    button(YES, tr("确认一步", "Approve"))?;
    button(ALL, tr("全部停止", "Stop all"))?;
    button(RESET, tr("返回分配", "Edit tasks"))
}

fn put(h: HWND, s: &str) {
    if text(h) != s {
        set(h, s);
    }
}

impl Window {
    pub(in super::super::super) fn layout_lanes(&self, w: i32, bottom: i32, p: i32) {
        let placed = |id, x, y, width, height| unsafe {
            let _ = MoveWindow(self.child(id), x, y, width, height, true);
        };
        let row = w - 2 * p;
        placed(TOGGLE, w - p - px(344), px(11), px(125), px(32));
        placed(SENTENCE, p, px(68), row - px(192), px(32));
        placed(SPLIT, w - p - px(183), px(68), px(74), px(32));
        placed(RELOAD, w - p - px(101), px(68), px(101), px(32));
        let active = !self.desktop.lanes.jobs.is_empty();
        for i in 0..MAX {
            let edit_y = px(116) + i as i32 * ((bottom - px(227)) / 3).max(px(82));
            let y = px(67) + px(57) * i as i32;
            if active {
                placed(LABEL + i, p, y, row - px(255), px(23));
            } else {
                placed(LABEL + i, p, edit_y + px(5), px(40), px(24));
            }
            placed(PICK + i, p + px(41), edit_y, row - px(41), px(188));
            placed(GOAL + i, p + px(41), edit_y + px(36), row - px(155), px(31));
            placed(CHECK + i, w - p - px(104), edit_y + px(36), px(104), px(31));
            placed(STATE + i, p, y + px(23), row - px(255), px(21));
            for (base, offset, width) in [(VIEW, 247, 84), (PAUSE, 157, 81), (HALT, 70, 70)] {
                placed(base + i, w - p - px(offset), y + px(3), px(width), px(34));
            }
        }
        let y = bottom - px(112);
        let detail_y = px(67) + px(57) * self.desktop.lanes.jobs.len() as i32;
        placed(DETAIL, p, detail_y, row, y - detail_y - px(10));
        placed(NOTE, p, y + px(2), row - px(168), px(38));
        placed(START, w - p - px(156), y, px(156), px(36));
        placed(ALL, p, y, px(126), px(36));
        placed(RESET, p, y, px(126), px(36));
        placed(NO, w - p - px(249), y, px(97), px(36));
        placed(YES, w - p - px(144), y, px(144), px(36));
    }

    pub(in super::super::super) fn refresh_lanes(&self) {
        let board = &self.desktop.lanes;
        let open = self.desktop.open && board.open;
        let edit = open && board.jobs.is_empty();
        let tasks = open && !edit;
        let show = |id, on| unsafe {
            let _ = ShowWindow(self.child(id), if on { SW_SHOWNA } else { SW_HIDE });
        };
        let enable = |id, on| unsafe {
            let _ = EnableWindow(self.child(id), on);
        };
        show(TOGGLE, self.desktop.open && !self.settings && !self.scope.open);
        enable(
            TOGGLE,
            !self.desktop.busy() && self.voice.is_none() && !self.editor.busy(),
        );
        put(
            self.child(TOGGLE),
            if open {
                tr("单窗口", "One window")
            } else {
                tr("并行窗口", "Parallel")
            },
        );
        if open {
            for &id in DESK_IDS.iter().chain(&[REQUEST, 3, 4, TALK, STOP, DESK]) {
                show(id, false);
            }
            put(
                self.child(2),
                &format!("{}  ·  {}", tr("并行窗口", "Parallel tasks"), name(self.prefs.provider)),
            );
        }
        for id in [SENTENCE, SPLIT, RELOAD, NOTE, START] {
            show(id, edit);
        }
        for id in [YES, NO, DETAIL] {
            show(id, tasks);
        }
        show(ALL, tasks && board.busy());
        show(RESET, tasks && !board.busy());
        for i in 0..MAX {
            let live = tasks && i < board.jobs.len();
            show(LABEL + i, edit || live);
            if edit {
                put(self.child(LABEL + i), &format!("#{}", i + 1));
            }
            for id in [PICK, GOAL, CHECK] {
                show(id + i, edit);
            }
            for id in [STATE, VIEW, PAUSE, HALT] {
                show(id + i, live);
            }
        }
        if tasks {
            self.paint_lanes();
        }
    }

    fn paint_lanes(&self) {
        let board = &self.desktop.lanes;
        let enable = |id, on| unsafe {
            let _ = EnableWindow(self.child(id), on);
        };
        for (i, job) in board.jobs.iter().enumerate() {
            let paused = job.handle.paused();
            let selected = board.selected == Some(i);
            let name = job.title();
            put(
                self.child(LABEL + i),
                &if selected { format!("▸ {name}") } else { name },
            );
            let state = if let Some(review) = &job.review {
                let left = REVIEW_LIMIT.saturating_sub(review.since.elapsed()).as_secs() + 1;
                format!(
                    "{} · {left} s",
                    if paused {
                        tr("暂停中，核对倒计时继续", "Paused, review timer running")
                    } else {
                        tr("请核对本步", "Review required")
                    }
                )
            } else if paused && !job.done {
                tr("已暂停，超时后结束", "Paused until timeout").into()
            } else {
                job.note.clone()
            };
            put(self.child(STATE + i), &state);
            put(
                self.child(VIEW + i),
                if job.review.is_some() {
                    tr("核对", "Review")
                } else {
                    tr("查看", "View")
                },
            );
            put(
                self.child(PAUSE + i),
                if paused && !job.done {
                    tr("继续", "Resume")
                } else {
                    tr("暂停", "Pause")
                },
            );
            enable(PAUSE + i, !job.done);
            enable(HALT + i, !job.done);
        }
        let current = board.selected.and_then(|i| board.jobs.get(i));
        let info=current.map(Job::detail).unwrap_or_else(||tr(
            "选择任一路的「查看」或「核对」。每路独立处理，未经本步确认不会操作。",
            "Choose View or Review on a task. Each runs independently and waits for your approval before taking action.",
        ).into());
        put(self.child(DETAIL), &info);
        let ticket = board
            .ticket
            .filter(|_| current.is_some_and(|j| j.review.is_some() && !j.handle.stopped() && !j.handle.paused()));
        for (id, label) in [(NO, tr("拒绝", "Deny")), (YES, tr("确认一步", "Approve"))] {
            let button = self.child(id);
            put(
                button,
                &if let Some(job) = current {
                    format!("{label} #{}", job.handle.id())
                } else {
                    label.to_owned()
                },
            );
            // SAFETY: store a small integer, never a Rust pointer.
            unsafe {
                SetWindowLongPtrW(button, GWLP_USERDATA, ticket.map_or(0, |t| t.0));
            }
            enable(
                id,
                ticket.is_some_and(|(_, since)| id == NO || since.elapsed() >= Duration::from_millis(350)),
            );
        }
    }

    fn uncheck(&mut self, i: usize) {
        self.desktop.lanes.checked[i] = None;
        unsafe {
            SendMessageW(self.child(CHECK + i), BM_SETCHECK, Some(WPARAM(0)), None);
        }
    }

    fn fill_lane_choices(&mut self) {
        let cue = |input: HWND, value: &str| unsafe {
            let s = wide(value);
            SendMessageW(
                input,
                EM_SETCUEBANNER,
                Some(WPARAM(1)),
                Some(LPARAM(s.as_ptr() as isize)),
            );
        };
        cue(
            self.child(SENTENCE),
            tr(
                "一边在浏览器查价格，一边在 Excel 整理数据",
                r#"in "Notes" type Test, while in Excel search"#,
            ),
        );
        for i in 0..MAX {
            self.uncheck(i);
            cue(
                self.child(GOAL + i),
                tr("仅此窗口要做的事", "Task for this window only"),
            );
            let combo = self.child(PICK + i);
            let placeholder = if i == 2 {
                tr("第三个窗口（可选）", "Third window (optional)")
            } else {
                tr("选择已打开的窗口", "Select an open window")
            };
            unsafe {
                SendMessageW(combo, CB_RESETCONTENT, None, None);
                SendMessageW(combo, CB_SETDROPPEDWIDTH, Some(WPARAM(px(640) as usize)), None);
                for (j, title) in std::iter::once(placeholder.to_string())
                    .chain(self.desktop.targets.iter().map(label))
                    .enumerate()
                {
                    let s = wide(&title);
                    if SendMessageW(combo, CB_ADDSTRING, None, Some(LPARAM(s.as_ptr() as isize))).0 != j as isize {
                        SendMessageW(combo, CB_RESETCONTENT, None, None);
                        break;
                    }
                }
                SendMessageW(combo, CB_SETCURSEL, Some(WPARAM(0)), None);
            }
        }
    }

    fn split_sentence(&mut self) {
        let Some(tasks) = policy::prefill(&text(self.child(SENTENCE)), &self.desktop.targets) else {
            self.status(tr(
                "请写明各自的窗口和独立任务，例如“一边在浏览器查价格，一边在 Excel 整理数据”。也可直接填下方各路。",
                "Name each window and separate task, e.g. “in Edge search, while in Excel filter”. Or fill in the rows below.",
            ));
            return;
        };
        for i in 0..MAX {
            self.uncheck(i);
            let (index, goal) = tasks
                .get(i)
                .map_or((0, ""), |(n, s)| (n.map_or(0, |j| j + 1), s.as_str()));
            unsafe {
                SendMessageW(self.child(PICK + i), CB_SETCURSEL, Some(WPARAM(index)), None);
            }
            set(self.child(GOAL + i), goal);
        }
        self.status(tr(
            "已拆分，尚未发送。请手动选择缺失或重名的窗口，核对每路目标和任务。",
            "Nothing sent. Select any missing or ambiguous window and check each task.",
        ));
    }

    fn assignment(&self, i: usize) -> Result<Option<Assignment>, Issue> {
        let combo = self.child(PICK + i);
        let index = unsafe { SendMessageW(combo, CB_GETCURSEL, None, None).0 };
        let goal = text(self.child(GOAL + i)).trim().to_owned();
        if index == 0 && goal.is_empty() {
            return Ok(None);
        }
        if index <= 0
            || goal.is_empty()
            || unsafe { SendMessageW(combo, CB_GETCOUNT, None, None).0 } != self.desktop.targets.len() as isize + 1
        {
            return Err(Issue::Missing);
        }
        let target = self
            .desktop
            .targets
            .get(index as usize - 1)
            .ok_or(Issue::Stale)?
            .clone();
        if !policy::independent(&goal) {
            return Err(Issue::InvalidPlan);
        }
        Ok(Some(Assignment { target, goal }))
    }

    fn checked_tasks(&self) -> Result<Vec<Assignment>, Issue> {
        let mut tasks = Vec::new();
        for i in 0..MAX {
            let current = self.assignment(i)?;
            let checked = unsafe { SendMessageW(self.child(CHECK + i), BM_GETCHECK, None, None).0 == 1 };
            if checked != current.is_some() || current != self.desktop.lanes.checked[i] {
                return Err(Issue::Stale);
            }
            if let Some(task) = current {
                if i != tasks.len() {
                    return Err(Issue::Missing);
                }
                tasks.push(task);
            }
        }
        policy::validate(&tasks)?;
        Ok(tasks)
    }

    fn task_error(&self, error: Issue) {
        self.status(match error {
            Issue::Missing => tr(
                "请填好前两路的窗口和任务，第三路可留空。",
                "Choose a window and task for the first two rows. The third is optional.",
            ),
            Issue::Ambiguous => tr("每一路都要选择不同窗口。", "Select a different window for each task."),
            Issue::Stale => tr(
                "请逐路核对窗口和任务，并勾选「已核对」。",
                "Review the window and task in each row and mark it Checked.",
            ),
            _ => tr(
                "每路限 512 字，只能操作所选窗口。请移除跨窗传值、启动或接管指令。",
                "Up to 512 characters per task. Remove transfers, launches or takeover commands.",
            ),
        });
    }

    fn start_lanes(&mut self) {
        let tasks = match self.checked_tasks() {
            Ok(tasks) => tasks,
            Err(e) => {
                self.task_error(e);
                return;
            }
        };
        let provider = self.prefs.provider;
        if !self.worker.as_ref().is_some_and(Service::ready)
            || matches!(provider, Provider::Sample | Provider::Existing)
            || !freefall_windows::portable::available()
        {
            self.status(tr(
                "需要内置大脑。请先在写作页选择模型并启动服务。",
                "Bundled planner required. Start a model on the writing page first.",
            ));
            return;
        }
        let destination = if provider == Provider::ChatGPT {
            tr(
                "发往 OpenAI，使用订阅中的 Codex 额度。",
                "Sent to OpenAI using your plan’s Codex allowance.",
            )
        } else if provider.cloud() {
            tr(
                "发往云模型，多路可能多次计费。",
                "Cloud model. Multiple tasks and calls may incur charges.",
            )
        } else {
            tr("交给你选择的本机模型服务。", "Uses your chosen local model service.")
        };
        let titles = tasks
            .iter()
            .enumerate()
            .map(|(i, a)| format!("#{} · {}", i + 1, label(&a.target)))
            .collect::<Vec<_>>()
            .join("\n");
        let disclosure = tr(
            "每个窗口分别发送本路任务、应用名、可见控件名称和位置及本路步骤记录。可能含私人信息。不录音、不发画面、不读剪贴板、不跨窗口传值。\n\n每步需你核对。只用后台控件，填写也可能触发提交。暂停不延长核对时间。保持本窗口在前台，按 Esc 或「全部停止」中止。已提交的操作无法撤销。\n\n开始这些独立任务？",
            "Each task shares its own instruction, app name, visible control labels and positions, and step history. These may include private data. No audio, images, clipboard access or transfers between windows.\n\nReview every step. Background controls only. Filling a field may submit it. Pausing does not extend review deadlines. Keep this panel active. Esc or Stop all cancels pending work. Submitted actions cannot be undone.\n\nStart these separate tasks?",
        );
        if !ask(
            self.h,
            &format!(
                "{} · {}\n{destination}\n\n{titles}\n\n{disclosure}",
                name(provider),
                self.prefs.model
            ),
        ) {
            self.status(tr("未开始，未读取目标控件。", "Cancelled before reading controls."));
            return;
        }
        if self.checked_tasks().as_ref() != Ok(&tasks) || unsafe { GetForegroundWindow() } != self.h {
            self.status(issue(Issue::Stale));
            return;
        }
        // No worker starts unless the UI can service lane events.
        if unsafe { SetTimer(Some(self.h), TIMER, 16, None) } == 0 {
            self.status(issue(Issue::Unavailable));
            return;
        }
        if let Err(e) = self.launch_lanes(tasks) {
            unsafe {
                let _ = KillTimer(Some(self.h), TIMER);
            }
            self.status(issue(e));
            return;
        }
        self.layout();
        self.refresh();
        self.status(tr(
            "选择「核对」查看该路操作。切离主窗或按 Esc 会停止全部，不能撤销已提交的步骤。",
            "Choose Review to inspect a step. Leaving the panel or pressing Esc stops all tasks. Submitted steps cannot be undone.",
        ));
    }

    pub(in super::super::super) fn lane_focus(&self) -> usize {
        if self.desktop.lanes.jobs.is_empty() {
            SENTENCE
        } else {
            DETAIL
        }
    }

    pub(in super::super::super) fn has_lane_drafts(&self) -> bool {
        self.desktop.parallel()
            && (!text(self.child(SENTENCE)).is_empty() || (0..MAX).any(|i| !text(self.child(GOAL + i)).is_empty()))
    }

    fn toggle_lanes(&mut self) {
        let open = !self.desktop.parallel();
        self.clear_mark();
        self.clear_results();
        self.desktop.lanes.reset();
        self.desktop.lanes.open = open;
        unsafe {
            SendMessageW(self.child(PICTURE), BM_SETCHECK, Some(WPARAM(0)), None);
        }
        if open {
            self.fill_lane_choices();
            let instruction = text(self.child(REQUEST));
            set(self.child(SENTENCE), &instruction);
            self.status(tr(
                "选择两个或三个不同的窗口，分别填写任务，也可先拆分一句话。",
                "Choose two or three windows. Fill each task or split a sentence first.",
            ));
            if policy::prefill(&instruction, &self.desktop.targets).is_some() {
                self.split_sentence();
            }
        } else {
            for i in 0..MAX {
                self.uncheck(i);
                for id in [LABEL, GOAL, STATE] {
                    set(self.child(id + i), "");
                }
                unsafe {
                    SendMessageW(self.child(PICK + i), CB_RESETCONTENT, None, None);
                }
            }
            set(self.child(SENTENCE), "");
            set(self.child(DETAIL), "");
            set(self.child(HELP), guide());
            self.status(tr("已返回单窗口操作。", "Back to one window."));
        }
        self.page(false);
        self.layout();
        if open {
            unsafe {
                let _ = SetFocus(Some(self.child(SENTENCE)));
            }
        }
    }

    pub(in super::super::super) fn lane_action(&mut self, id: usize, ticket: isize) {
        if self.scope.open || !self.desktop.open || self.settings || self.voice.is_some() || self.editor.busy() {
            return;
        }
        if id == TOGGLE && !self.desktop.busy() {
            if !self.desktop.parallel() && self.offer_scope(&text(self.child(REQUEST))) {
                return;
            }
            self.toggle_lanes();
            return;
        }
        if !self.desktop.parallel() {
            return;
        }
        if self.desktop.lanes.jobs.is_empty() {
            if id == START {
                self.start_lanes();
            } else if id == SPLIT {
                let line = text(self.child(SENTENCE));
                if freefall_windows::research::suggest(&line).is_some() {
                    if (0..MAX).any(|i| !text(self.child(GOAL + i)).is_empty()) {
                        self.status(tr("检索后写同一份文档需要顺序处理。请保留本页任务，再从单窗口页使用公开检索。",
                            "One document needs an ordered search. Preserve your tasks and use Public search from One window."));
                    } else {
                        self.toggle_lanes();
                        self.offer_scope(&line);
                    }
                } else {
                    self.split_sentence();
                }
            } else if id == RELOAD {
                self.refresh_targets();
                self.fill_lane_choices();
            } else if (CHECK..CHECK + MAX).contains(&id) {
                let i = id - CHECK;
                if unsafe { SendMessageW(self.child(id), BM_GETCHECK, None, None).0 } == 1 {
                    match self.assignment(i) {
                        Ok(Some(task)) => self.desktop.lanes.checked[i] = Some(task),
                        other => {
                            self.uncheck(i);
                            self.task_error(other.err().unwrap_or(Issue::Missing));
                        }
                    }
                } else {
                    self.uncheck(i);
                }
            } else if (PICK..PICK + MAX).contains(&id) || (GOAL..GOAL + MAX).contains(&id) {
                self.uncheck(id % 10);
            }
            return;
        }
        match id {
            ALL => {
                self.end_desktop();
                return;
            }
            RESET if !self.desktop.busy() => {
                self.desktop.lanes.reset();
                for i in 0..MAX {
                    self.uncheck(i);
                    set(self.child(STATE + i), "");
                }
                set(self.child(DETAIL), "");
                self.layout();
                self.refresh();
                self.status(tr(
                    "请再次核对。不要重复执行结果不明的步骤。",
                    "Review again. Avoid repeating steps with an uncertain result.",
                ));
                return;
            }
            YES | NO => {
                let actual = text(self.child(DETAIL));
                let owner = self.h;
                let button = self.child(id);
                self.desktop.lanes.decide(ticket, id == YES, &actual, |t| {
                    still_bound(t) && unsafe { GetForegroundWindow() == owner && GetFocus() == button }
                });
            }
            _ => {
                let i = id % 10;
                let board = &mut self.desktop.lanes;
                let Some(job) = board.jobs.get_mut(i) else {
                    return;
                };
                match id - i {
                    VIEW => board.show(i),
                    PAUSE if !job.done => {
                        job.handle.set_paused(!job.handle.paused());
                        job.cursor = None;
                        if board.selected == Some(i) {
                            board.ticket = None;
                        }
                    }
                    HALT if !job.done => {
                        job.cancel(tr("已停止", "Stopped"));
                        if board.selected == Some(i) {
                            board.ticket = None;
                        }
                    }
                    _ => return,
                }
            }
        }
        self.finish_or_paint();
    }

    fn finish_or_paint(&self) {
        if self.desktop.lanes.busy() {
            self.paint_lanes();
            return;
        }
        ACTIVE.with(|cell| {
            cell.replace(None);
        });
        unsafe {
            let _ = KillTimer(Some(self.h), TIMER);
        }
        self.refresh();
        self.status(tr(
            "并行任务已结束。请逐路查看记录并核对应用中的结果。",
            "Tasks ended. Inspect each record and verify the actual results.",
        ));
    }

    pub(in super::super::super) fn collect_lanes(&mut self) {
        if !self.desktop.lanes.busy() {
            unsafe {
                let _ = KillTimer(Some(self.h), TIMER);
            }
            return;
        }
        if unsafe { GetForegroundWindow() } != self.h || !self.desktop.parallel() || self.folded {
            self.end_desktop();
            return;
        }
        if self.desktop.lanes.tick() {
            self.finish_or_paint();
        }
    }
}

/// Self-test fixtures. Only private controls and channels, no service,
/// watcher, foreground inspection, external HWNDs or user input.
impl Window {
    pub(in super::super::super) fn check_lanes(&mut self) -> Result<(), ()> {
        let target = |window, title: &str| Target {
            window,
            pid: 5,
            created: 81,
            title: title.into(),
            image: "sample.exe".into(),
        };
        self.desktop.targets = vec![
            target(201, "Line one"),
            target(202, "Line two"),
            target(203, "Line three"),
        ];
        cursor::offline_check(&self.desktop.targets[0])?;
        self.lane_action(TOGGLE, 0);
        let original = text(self.child(REQUEST));
        set(
            self.child(SENTENCE),
            "一边在「Line one」查价格，一边在「Line two」整理，同时在「Line three」拟标题",
        );
        self.lane_action(SPLIT, 0);
        if !self.has_lane_drafts() || self.checked_tasks().is_ok() {
            return Err(());
        }
        for i in 0..MAX {
            unsafe {
                SendMessageW(self.child(CHECK + i), BM_SETCHECK, Some(WPARAM(1)), None);
            }
            self.lane_action(CHECK + i, 0);
        }
        let tasks = self.checked_tasks().map_err(|_| ())?;
        if tasks.len() != 3 || tasks[1].goal != "整理" || tasks[2].target.window != 203 {
            return Err(());
        }
        set(self.child(GOAL + 1), "changed");
        if self.checked_tasks().is_ok() {
            return Err(());
        }
        self.lane_action(GOAL + 1, 0);
        if self.desktop.lanes.checked[1].is_some() || self.desktop.lanes.checked[2].is_none() {
            return Err(());
        }

        let id = batch_id().map_err(|_| ())?;
        if id.len() != 36
            || id.as_bytes()[14] != b'4'
            || id.to_ascii_lowercase() != id
            || id == batch_id().map_err(|_| ())?
        {
            return Err(());
        }
        for tampered in [true, false] {
            let mut pending = Board::default();
            let pair = LaneHandle::group_of(batch_id().map_err(|_| ())?, 2).map_err(|_| ())?;
            let (request, mut job) = prepare(0, tasks[0].clone(), &pair[0]);
            job.receive(Event::LanePreview(Instant::now(), "Step A".to_owned()));
            pending.jobs.push(job);
            pending.show(0);
            let ticket = pending.ticket.ok_or(())?.0;
            pending.ticket = Some((ticket, Instant::now() - Duration::from_secs(1)));
            let mut visible = pending.jobs[0].detail();
            if tampered {
                visible.push('!');
            }
            // Either the displayed content or the live target has changed.
            pending.decide(ticket, true, &visible, |_| tampered);
            if request.reply.try_recv() != Ok(false) || !pair[0].stopped() || pair[1].stopped() {
                return Err(());
            }
        }
        let handles = LaneHandle::group_of(id, MAX).map_err(|_| ())?;
        let mut workers = Vec::new();
        for (i, (assignment, handle)) in tasks.into_iter().zip(&handles).enumerate() {
            let (mut worker, mut job) = prepare(0, assignment, handle);
            let context = Context {
                target: worker.t.clone(),
                bounds: [0, 0, 800, 600],
                foreground: 0,
                thread_focus: [0; 3],
                controls: Vec::new(),
            };
            if worker.mode != Mode::Review
                || worker.auto_actions
                || worker.takeover
                || worker.run(Work::LocalOcr) != Err(Issue::InvalidPlan)
                || worker.lane_point(&context, &Action::Maximize) != Err(Issue::InvalidPlan)
            {
                return Err(());
            }
            worker
                .events
                .send(Event::LanePreview(Instant::now(), format!("Only {i}\nStep {i}")))
                .map_err(|_| ())?;
            if !job.tick(false) || job.review.is_none() {
                return Err(());
            }
            self.desktop.lanes.jobs.push(job);
            workers.push(worker);
        }
        self.layout();
        self.refresh();
        self.action(DESK);
        if !self.desktop.parallel() || !self.desktop.busy() || unsafe { IsWindowEnabled(self.child(YES)).as_bool() } {
            return Err(());
        }
        self.lane_action(VIEW, 0);
        let first = text(self.child(DETAIL));
        let old = self.desktop.lanes.ticket.ok_or(())?.0;
        if !first.contains("[#1 · sample.exe · Line one]")
            || !first.contains("Only 0\r\nStep 0")
            || first.contains("整理")
        {
            return Err(());
        }
        self.lane_action(VIEW + 1, 0);
        let second = text(self.child(DETAIL));
        let now = self.desktop.lanes.ticket.ok_or(())?.0;
        if old == now
            || !second.contains("[#2 · sample.exe · Line two]")
            || second.contains("Only 0")
            || unsafe { GetWindowLongPtrW(self.child(YES), GWLP_USERDATA) } != now
        {
            return Err(());
        }
        self.desktop.lanes.decide(old, true, &second, |_| true);
        self.lane_action(PAUSE, 0);
        let earlier = Instant::now() - Duration::from_secs(1);
        let board = &mut self.desktop.lanes;
        if board.ticket.ok_or(())?.0 != now
            || !handles[0].paused()
            || handles[1].paused()
            || workers.iter().any(|worker| worker.reply.try_recv().is_ok())
        {
            return Err(());
        }
        board.ticket = Some((now, earlier));
        board.decide(now, true, &second, |t| t.window == 202);
        board.decide(now, true, &second, |_| true);
        if workers[1].reply.try_recv() != Ok(true) || workers.iter().any(|worker| worker.reply.try_recv().is_ok()) {
            return Err(());
        }
        handles[1].claim().map_err(|_| ())?;
        handles[1].gate().received().map_err(|_| ())?;
        self.lane_action(PAUSE, 0);
        self.lane_action(VIEW, 0);
        let ticket = self.desktop.lanes.ticket.ok_or(())?.0;
        self.lane_action(NO, ticket);
        if workers[0].reply.try_recv() != Ok(false) || !handles[0].stopped() || handles[1].stopped() {
            return Err(());
        }
        self.lane_action(VIEW + 2, 0);
        let third = text(self.child(DETAIL));
        let board = &mut self.desktop.lanes;
        let ticket = board.ticket.ok_or(())?.0;
        board.ticket = Some((ticket, earlier));
        board.jobs[2].review.as_mut().ok_or(())?.since = earlier - REVIEW_LIMIT;
        board.decide(ticket, true, &third, |_| true);
        if workers[2].reply.try_recv() != Ok(false) || !handles[2].stopped() || handles[1].stopped() {
            return Err(());
        }
        ACTIVE.with(|cell| {
            cell.replace(Some((self.h.0 as isize, handles[0].clone())));
        });
        if notification(self.h, ALL, BN_CLICKED, LPARAM(0)).is_some() || handles[1].stopped() {
            return Err(());
        }
        let t = Instant::now();
        // Send only the control notification to this hidden owner. It
        // must synchronously block further commits, before posted actions.
        unsafe {
            SendMessageW(
                self.h,
                WM_COMMAND,
                Some(WPARAM(ALL)),
                Some(LPARAM(self.child(ALL).0 as isize)),
            );
        }
        if handles.iter().any(|h| !h.stopped()) || t.elapsed() >= Duration::from_millis(50) {
            return Err(());
        }
        self.lane_action(ALL, 0);
        if self.desktop.busy() || handles.iter().any(|h| !h.stopped()) || workers[1].reply.try_recv() != Ok(false) {
            return Err(());
        }
        self.lane_action(RESET, 0);
        self.lane_action(TOGGLE, 0);
        self.desktop.targets.clear();
        if !self.desktop.open
            || self.desktop.parallel()
            || text(self.child(REQUEST)) != original
            || !text(self.child(DETAIL)).is_empty()
        {
            return Err(());
        }
        Ok(())
    }
}
