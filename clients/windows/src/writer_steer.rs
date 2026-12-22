//! A correction is scoped to an existing user-owned UIA session. The old
//! request stays in its disabled control until this task ends. An amendment
//! can never become a new, unbound task or be sent by a speech callback.
use super::*;
use freefall_client_core::session::window::{Update, WindowClient};
pub(super) use freefall_windows::desktop::steer::{Control, Phase};
use freefall_windows::{desktop::steer::suitable, portable::SessionWorker};
use std::sync::Weak;
use windows::Win32::{
    System::Com::CoCreateGuid,
    UI::{Controls::EM_SETCUEBANNER, Input::KeyboardAndMouse::GetFocus},
};

const REVISE: usize = 430;
pub(in super::super) const DELTA: usize = 431;
const SEND: usize = 432;
pub(in super::super) const SPEAK: usize = 433;
pub(in super::super) const REPLY_TALK: usize = 434;

pub(super) fn for_task(job: &Work, original: &str, t: &Target, gate: &Arc<Gate>) -> Option<Arc<Control>> {
    let Work::Session {
        goal,
        mode: Mode::Review,
        pictures: false,
        ..
    } = job
    else {
        return None;
    };
    (goal == original && suitable(goal)).then(|| Arc::new(Control::new(t.clone(), gate.clone())))
}

pub(super) fn restart() -> &'static str {
    tr(
        "已停止。请核对窗口后重新输入完整任务。此前的操作不会撤销。",
        "Stopped. Check the window and enter the full task again. Earlier actions are not undone.",
    )
}

fn guide_draft() -> &'static str {
    tr(
        "旧任务已停止，问题未发送。请在任务框修改问题，核对窗口后再开始指引。",
        "Old task stopped. Question not sent. Edit it in the task box and check the window before starting guidance.",
    )
}

pub(super) fn target_current(t: &Target) -> bool {
    let raw = probe::raw_window(probe::hwnd(t.window));
    !raw.iconic && identify(raw).as_ref() == Some(t)
}

impl Request {
    pub(super) fn ask_detail(
        &mut self,
        prompt: &str,
        seconds: u64,
        start: Instant,
        deadline: Instant,
    ) -> Result<String, Issue> {
        use std::sync::atomic::{AtomicIsize, Ordering};
        static TICKET: AtomicIsize = AtomicIsize::new(-1);
        self.valid()?;
        if !desktop::clean(prompt) || !(1..=180).contains(&seconds) {
            return Err(Issue::InvalidPlan);
        }
        let (answer, replies) = mpsc::channel();
        let until = deadline
            .min(Instant::now() + Duration::from_secs(seconds))
            .min(start + session::SESSION_DURATION);
        if Instant::now() >= until {
            return Err(Issue::Timeout);
        }
        let ticket = TICKET.fetch_sub(1, Ordering::Relaxed);
        self.gate.reserve_question()?;
        self.events
            .send(Event::Question(QuestionSlot {
                ticket,
                until,
                target: self.t.clone(),
                prompt: prompt.to_owned(),
                answer,
            }))
            .map_err(|_| Issue::Stale)?;
        loop {
            if !self.gate.question_pending() {
                return Err(Issue::Stale);
            }
            if Instant::now() >= until {
                return Err(Issue::Timeout);
            }
            match replies.recv_timeout(Duration::from_millis(100)) {
                Ok(reply) => {
                    if Instant::now() >= until {
                        return Err(Issue::Timeout);
                    }
                    self.gate.resume_after_reply()?;
                    self.since = Instant::now();
                    self.valid()?;
                    return Ok(reply);
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {}
                Err(_) => return Err(Issue::Stale),
            }
        }
    }

    fn revision_check(&mut self, control: &Control) -> Result<(), Issue> {
        control.live()?;
        if control.target != self.t
            || self.takeover
            || self.lane.is_some()
            || self.after.is_some()
            || self.mode != Mode::Review
            || self.auto_actions
        {
            return Err(Issue::Stale);
        }
        self.since = Instant::now();
        if !target_current(&self.t) {
            return Err(Issue::Stale);
        }
        // The dialog can open or close during the identity check. Inspect
        // the current phase after the potentially slow process lookup.
        // Activation of another app cancels the shared gate synchronously.
        let owner_active = || unsafe { GetForegroundWindow().0 as isize == self.owner };
        if !owner_active() && control.status().0 != Phase::Confirming && !owner_active() {
            return Err(Issue::Stale);
        }
        control.live()
    }

    fn revision_poll(&mut self, client: &mut WindowClient<SessionWorker>, control: &Control) -> Result<(), Issue> {
        self.revision_check(control)?;
        match client.poll(Duration::from_millis(20)) {
            Ok(None | Some(Update::Progress)) => self.revision_check(control),
            _ => Err(Issue::Stale),
        }
    }

    pub(super) fn steer_delta(&mut self, client: &mut WindowClient<SessionWorker>) -> Result<String, Issue> {
        let control = self.steer.clone().ok_or(Issue::Stale)?;
        self.revision_check(&control)?;
        // SAFETY: system-generated UUID, no input buffers or callbacks.
        let nonce = format!("{:?}", unsafe { CoCreateGuid() }.map_err(|_| Issue::Unavailable)?).to_ascii_lowercase();
        client.request_steering(&nonce).map_err(|_| Issue::Stale)?;
        while !client.steering_ready() {
            self.revision_poll(client, &control)?;
        }
        control.stopped()?;
        loop {
            self.revision_poll(client, &control)?;
            if let Some(delta) = control.take_approved()? {
                self.revision_check(&control)?;
                return Ok(delta);
            }
        }
    }

    pub(super) fn steer_resume(&mut self, client: &mut WindowClient<SessionWorker>, delta: &str) -> Result<(), Issue> {
        let control = self.steer.clone().ok_or(Issue::Stale)?;
        self.revision_check(&control)?;
        client.revise(delta).map_err(|_| Issue::Stale)?;
        while !client.can_steer() {
            self.revision_poll(client, &control)?;
        }
        control.resumed()?;
        self.progress(tr(
            "已按修改继续规划。每步仍需确认。",
            "Planning with your change. Each action still needs review.",
        ))
    }
}

thread_local! {
    static ACTIVE:std::cell::RefCell<Option<(isize,Weak<Control>)>>=const{std::cell::RefCell::new(None)};
}

fn active(owner: HWND) -> Option<Arc<Control>> {
    ACTIVE.with(|slot| {
        slot.borrow()
            .as_ref()
            .filter(|(h, _)| *h == owner.0 as isize)
            .and_then(|(_, s)| s.upgrade())
    })
}

pub(in super::super) fn correction_caption(owner: HWND) -> bool {
    active(owner).is_some_and(|control| control.attempted())
}

pub(in super::super) fn emergency(owner: HWND) {
    if let Some(control) = active(owner)
        && (control.status().0.pending() || control.revised())
    {
        control.abort();
    }
}

pub(in super::super) fn action(id: usize) -> bool {
    (REVISE..=REPLY_TALK).contains(&id)
}

pub(in super::super) fn notification(owner: HWND, id: usize, code: u32, source: LPARAM) -> Option<isize> {
    if code != BN_CLICKED || !matches!(id, REVISE | SEND) {
        return None;
    }
    // SAFETY: only live, focused buttons of our own foreground window.
    let ticket = unsafe {
        let button = GetDlgItem(Some(owner), id as i32).ok()?;
        if source.0 != button.0 as isize
            || GetFocus() != button
            || GetForegroundWindow() != owner
            || !IsWindowVisible(button).as_bool()
            || !IsWindowEnabled(button).as_bool()
        {
            return None;
        }
        GetWindowLongPtrW(button, GWLP_USERDATA)
    };
    if id == SEND && ticket < 0 {
        return Some(ticket);
    }
    let control = active(owner)?;
    if ticket == 0 || ticket != control.status().1 {
        return None;
    }
    if id == REVISE {
        // Reserve synchronously. A queued ACTION notification alone could
        // lose a race with the worker receiving its first command.
        let _ = control.request(ticket);
    }
    Some(ticket)
}

pub(in super::super) fn build(
    make: &impl Fn(usize, PCWSTR, &str, u32, usize) -> windows::core::Result<()>,
) -> windows::core::Result<()> {
    let button = |id, s| make(id, w!("BUTTON"), s, WS_TABSTOP.0 | BS_PUSHBUTTON as u32, 1);
    button(REVISE, tr("改口 F8", "Revise F8"))?;
    button(SPEAK, tr("按住说", "Hold to talk"))?;
    button(REPLY_TALK, tr("按住回答", "Hold to reply"))?;
    make(
        DELTA,
        w!("EDIT"),
        "",
        (WS_TABSTOP | WS_BORDER).0 | ES_AUTOHSCROLL as u32,
        3,
    )?;
    button(SEND, tr("核对修改", "Review change"))
}

fn prompt(t: &Target, delta: &str) -> String {
    format!(
        "{}\n{}\n\n{}\n{}\n\n{}",
        tr("仅限当前窗口", "Current window only"),
        label(t),
        tr("本次修改", "Your change"),
        delta,
        tr(
            "旧计划已停止。将向同一会话的所选模型发送以上修改及该窗口最新的控件名称与位置，可能计费。不附图，不发送录音。最多填写一个空白输入框，填写前仍需确认。继续？",
            "The old plan stopped. Share this change and fresh control labels and positions with the same model in this session? Charges may apply. No images or recordings. Up to one empty field can be filled after a separate review."
        )
    )
}

impl Window {
    fn steering(&self) -> Option<&Arc<Control>> {
        self.desktop.pending.as_ref()?.steer.as_ref()
    }

    pub(in super::super) fn steering_in_progress(&self) -> bool {
        self.steering()
            .is_some_and(|s| s.status().0.pending() || s.status().0 == Phase::Failed)
    }

    pub(in super::super) fn steer_voice_ticket(&self) -> Option<isize> {
        let control = self.steering()?;
        let (phase, ticket) = control.status();
        (phase == Phase::Editing && self.desktop.steer_view == Some((phase, ticket)) && control.live().is_ok())
            .then_some(ticket)
    }

    pub(in super::super) fn layout_steering(&self, w: i32, p: i32) {
        let hint = wide(tr("只写要修改的部分", "Only the change, in your own words"));
        unsafe {
            for id in [REVISE, SPEAK, REPLY_TALK] {
                let _ = MoveWindow(self.child(id), w - p - px(101), px(205), px(101), px(32), true);
            }
            let edit = self.child(DELTA);
            let _ = MoveWindow(edit, p, px(96), w - 2 * p - px(144), px(34), true);
            let _ = MoveWindow(self.child(SEND), w - p - px(134), px(95), px(134), px(36), true);
            SendMessageW(
                edit,
                EM_SETCUEBANNER,
                Some(WPARAM(1)),
                Some(LPARAM(hint.as_ptr() as isize)),
            );
            let pad = px(10) as isize;
            SendMessageW(edit, EM_SETMARGINS, Some(WPARAM(3)), Some(LPARAM(pad | pad << 16)));
        }
    }

    pub(in super::super) fn refresh_steering(&self) {
        let panel = self.desktop.open && !self.desktop.parallel() && !self.scope.open && !self.settings;
        let question = self.desktop.question.as_ref().filter(|_| panel);
        let asking = question.is_some();
        let current = self.steering().filter(|_| panel && !asking);
        ACTIVE.with(|slot| {
            slot.replace(current.map(|s| (self.h.0 as isize, Arc::downgrade(s))));
        });
        let (phase, ticket) = current.map_or((Phase::Waiting, 0), |s| s.status());
        let ticket = question.map_or(ticket, |q| q.ticket);
        let offered = phase == Phase::Offered;
        let editing = phase == Phase::Editing;
        let pending = phase.pending();
        let revised = current.is_some_and(|s| s.revised());
        let show = |id, on| unsafe {
            let _ = ShowWindow(self.child(id), if on { SW_SHOWNA } else { SW_HIDE });
        };
        for (id, visible) in [
            (REVISE, offered),
            (DELTA, pending || revised || asking),
            (SEND, pending || asking),
            (SPEAK, editing),
            (REPLY_TALK, asking),
        ] {
            unsafe {
                let child = self.child(id);
                if matches!(id, REVISE | SEND | REPLY_TALK) {
                    SetWindowLongPtrW(child, GWLP_USERDATA, if visible { ticket } else { 0 });
                }
                let _ = EnableWindow(
                    child,
                    visible
                        && (self.voice.is_none() || (id == DELTA && asking && self.reply_voice.is_some()))
                        && (editing || asking || id == REVISE),
                );
            }
            show(id, visible);
        }
        if panel {
            show(INSPECT, !offered && !editing && !asking);
            show(REQUEST, !pending && !revised && !asking);
            show(REVIEW, !pending && !asking);
            set(
                self.child(SEND),
                if asking {
                    tr("回答并继续", "Reply and resume")
                } else {
                    tr("核对修改", "Review change")
                },
            );
            let hint = wide(if asking {
                tr("只补充本次任务需要的信息", "Add the missing detail")
            } else {
                tr("只写要修改的部分", "Only the change, in your own words")
            });
            unsafe {
                SendMessageW(
                    self.child(DELTA),
                    EM_SETCUEBANNER,
                    Some(WPARAM(1)),
                    Some(LPARAM(hint.as_ptr() as isize)),
                );
            }
            set(
                self.child(3),
                if asking {
                    tr("等你回答 · 仅限本次任务", "Your reply · this task only")
                } else if pending {
                    tr(
                        "仅输入本次修改 · 75 秒内核对",
                        "Enter only the change · review within 75 seconds",
                    )
                } else if revised {
                    tr("已确认的修改", "Confirmed change")
                } else {
                    tr("窗口任务", "Window task")
                },
            );
        }
    }

    pub(super) fn sync_steering(&mut self) {
        if self.desktop.question.is_some() {
            return;
        }
        let Some(control) = self.steering().cloned() else {
            return;
        };
        let status = control.status();
        let phase = status.0;
        if phase == Phase::Failed || (phase.pending() && control.live().is_err()) {
            self.end_desktop();
            return;
        }
        if self.desktop.steer_view == Some(status) {
            return;
        }
        self.desktop.steer_view = Some(status);
        // The editor has its own absolute 75 s deadline. Once a new active
        // task is acknowledged, the planning timeout starts afresh.
        if control.revised()
            && phase == Phase::Locked
            && let Some(pending) = self.desktop.pending.as_mut()
        {
            pending.since = Instant::now();
        }
        self.refresh_steering();
        if phase == Phase::Stopping {
            set(self.child(DELTA), "");
            self.status(tr(
                "正在停止旧计划并核对任务…",
                "Stopping the original plan and checking the task…",
            ));
        } else if phase == Phase::Editing {
            set(self.child(DELTA), "");
            set(
                self.child(HELP),
                &format!(
                    "{}\r\n\r\n{}",
                    label(&control.target),
                    tr(
                        "旧计划已停止。请只输入修改的部分，或按住说话后校对文字。点「核对修改」确认后才发送。按 Esc 或停止将结束本次任务。",
                        "The original plan stopped. Type only the change or hold to dictate, then check the text. Review and confirm to send. Esc or Stop ends this task."
                    )
                ),
            );
            self.status(tr("请在 75 秒内核对修改。", "Review the change within 75 seconds."));
            unsafe {
                if IsWindowVisible(self.h).as_bool() {
                    let _ = SetFocus(Some(self.child(DELTA)));
                }
            }
        } else if matches!(phase, Phase::Approved | Phase::Submitting) {
            self.status(tr(
                "正在核对同一窗口并等待新任务…",
                "Checking the same window and waiting for the revised task…",
            ));
        } else if control.revised()
            && !phase.pending()
            && self.desktop.pending.as_ref().is_some_and(|p| p.log.is_empty())
        {
            set(
                self.child(HELP),
                &format!(
                    "{}\r\n\r\n{}",
                    label(&control.target),
                    tr(
                        "已确认修改。仅允许一次经核对的空白输入框填写。",
                        "Change confirmed. Only one reviewed entry in an empty field is allowed."
                    )
                ),
            );
        }
    }

    pub(super) fn clear_steering(&mut self) -> bool {
        if self.reply_voice.is_some() {
            self.finish_voice(Err(Failure::Cancelled));
        }
        if self.desktop.question.take().is_some() {
            set(self.child(DELTA), "");
            let log = self.desktop.pending.as_ref().map_or("", |p| p.log.as_str());
            set(self.child(HELP), log);
        }
        let changed = self
            .steering()
            .is_some_and(|s| s.attempted() || s.status().0 == Phase::Failed);
        self.desktop.steer_view = None;
        ACTIVE.with(|slot| {
            slot.replace(None);
        });
        if self.steer_voice.is_some() {
            self.finish_voice(Err(Failure::Cancelled));
        }
        if changed {
            set(self.child(REQUEST), "");
            set(self.child(DELTA), "");
            if self.desktop.pending.as_ref().is_some_and(|p| p.log.is_empty()) {
                set(self.child(HELP), "");
            }
        }
        changed
    }

    pub(in super::super) fn steer_key(&mut self) -> bool {
        if self.desktop.question.is_some() {
            return true;
        }
        let Some(control) = self.steering().cloned() else {
            return false;
        };
        let (phase, ticket) = control.status();
        if self.voice.is_some() || self.folded || unsafe { GetForegroundWindow() } != self.h {
            return false;
        }
        if phase != Phase::Offered {
            if self.desktop.steer_view == Some((Phase::Offered, ticket)) {
                control.abort();
                self.end_desktop();
                return true;
            }
            return false;
        }
        let _ = control.request(ticket);
        self.sync_steering();
        true
    }

    pub(super) fn show_question(&mut self, q: QuestionSlot) {
        if self.desktop.question.is_some()
            || self.steering_in_progress()
            || self.voice.is_some()
            || self.desktop.pending.as_ref().is_none_or(|p| !p.gate.question_pending())
            || q.until <= Instant::now()
        {
            self.end_desktop();
            return;
        }
        set(self.child(DELTA), "");
        set(
            self.child(HELP),
            &format!(
                "{}\r\n\r\n{}\r\n\r\n{}",
                tr("模型提问 · 任务已暂停", "Question from the model · Task paused"),
                q.prompt,
                tr(
                    "回答会发给当前模型。答框为空时可用「按住回答」。简短回答预览后自动发送，点编辑可修改，Esc 取消听写。不要提供密码、密钥或验证码。",
                    "Replies go to the current model. With an empty box, use Hold to reply. Short answers send after preview. Edit to change or Esc to cancel dictation. Never provide passwords, keys or codes."
                )
            ),
        );
        self.desktop.question = Some(q);
        self.desktop.reply_escape = false;
        self.refresh();
        self.status(tr(
            "输入回答或按住回答。点停止结束任务。",
            "Type or hold to reply. Stop ends the task.",
        ));
        if !self.folded && unsafe { GetForegroundWindow() } == self.h {
            unsafe {
                let _ = SetFocus(Some(self.child(DELTA)));
            }
        }
    }

    pub(in super::super) fn steer_action(&mut self, id: usize, ticket: isize) {
        if id == SEND && ticket < 0 {
            self.submit_question(ticket);
            return;
        }
        if self.desktop.question.is_some() {
            return;
        }
        let Some(control) = self.steering().cloned() else {
            return;
        };
        if ticket == 0 || ticket != control.status().1 || self.voice.is_some() || self.folded {
            return;
        }
        if id == REVISE {
            self.sync_steering();
            return;
        }
        if id != SEND || control.status().0 != Phase::Editing {
            return;
        }
        let delta = text(self.child(DELTA));
        if delta.trim().is_empty() {
            self.status(tr("请先输入需要修改的部分。", "Enter the change first."));
            return;
        }
        if desktop::guide_request::requested(&delta) || desktop::guide_request::unbound_follow_up(&delta) {
            // Editing starts only after the original plan stops. Cancel the
            // gate before keeping an editable draft. No approval or automatic
            // submission can carry over from the old action session.
            let keep = self.desktop.steer_view == Some((Phase::Editing, ticket))
                && control.live().is_ok()
                && self
                    .desktop
                    .pending
                    .as_ref()
                    .is_some_and(|p| p.line == text(self.child(REQUEST)))
                && desktop::clean(&delta);
            control.abort();
            self.end_desktop();
            if keep && !self.desktop.busy() && text(self.child(REQUEST)).is_empty() {
                set(self.child(REQUEST), &delta);
                if text(self.child(REQUEST)) == delta {
                    self.status(guide_draft());
                    self.refresh();
                }
            }
            return;
        }
        let unchanged = |win: &Window| {
            win.steering().is_some_and(|s| Arc::ptr_eq(s, &control))
                && win
                    .desktop
                    .pending
                    .as_ref()
                    .is_some_and(|p| p.line == text(win.child(REQUEST)))
                && text(win.child(DELTA)) == delta
                && target_current(&control.target)
        };
        if !unchanged(self)
            || control.review(ticket, delta.clone()).is_err()
            || !launch::ask_active(self, &prompt(&control.target, &delta))
            || !unchanged(self)
            || control.approve(ticket, &delta).is_err()
        {
            control.abort();
            self.end_desktop();
            return;
        }
        self.sync_steering();
    }
}

impl Window {
    /// Exercises the actual native controls and synthetic speech completion.
    /// No network, device, UIA, window enumeration or approval dialog.
    pub(in super::super) fn check_steering(&mut self) -> Result<(), ()> {
        let before = text(self.child(REQUEST));
        let original = "查找红色";
        let replacement = "改用蓝色";
        let t = Target {
            window: 17,
            pid: 22,
            created: 99,
            image: "Fixture".into(),
            title: "Example".into(),
        };
        let gate = Arc::new(Gate::default());
        let job = |mode, pictures| Work::Session {
            setup: Setup {
                provider: Provider::Sample,
                model: String::new(),
                key: String::new(),
            },
            goal: original.into(),
            mode,
            pictures,
        };
        for (mode, pictures) in [(Mode::Guide, false), (Mode::AutoFill, false), (Mode::Review, true)] {
            if for_task(&job(mode, pictures), original, &t, &gate).is_some() {
                return Err(());
            }
        }
        if for_task(&job(Mode::Review, false), "route", &t, &gate).is_some() {
            return Err(());
        }
        let control = for_task(&job(Mode::Review, false), original, &t, &gate).ok_or(())?;
        let (_tx, rx) = mpsc::channel();
        let (reply, _rx) = mpsc::channel();
        set(self.child(REQUEST), original);
        self.desktop.pending = Some(Pending {
            steer: Some(control.clone()),
            gate: gate.clone(),
            since: Instant::now(),
            rx,
            reply,
            line: original.into(),
            log: String::new(),
            takeover: false,
            full_desktop: false,
            target_window: t.window,
        });
        self.refresh();
        let shown = |h| unsafe { GetWindowLongPtrW(h, GWL_STYLE) & WS_VISIBLE.0 as isize != 0 };
        if shown(self.child(REVISE)) || shown(self.child(DELTA)) || !shown(self.child(REQUEST)) {
            return Err(());
        }
        // The same native text box may be reused, never its authority.
        // Show and dismiss a synthetic question without sending UI input.
        let (answer, replies) = mpsc::channel();
        gate.reserve_question().map_err(|_| ())?;
        // Even the interval before the queued question reaches the UI is
        // protected. Exercise the hotkey decision without polling real keys.
        let mut held = 0;
        let mut hotkey = || {
            held += 1;
            true
        };
        if self.prepare_voice(&mut hotkey) || !gate.question_pending() {
            return Err(());
        }
        self.show_question(QuestionSlot {
            ticket: -123,
            until: Instant::now() + Duration::from_secs(180),
            target: t.clone(),
            prompt: "Fixture question?".into(),
            answer,
        });
        if !shown(self.child(DELTA))
            || !shown(self.child(SEND))
            || shown(self.child(REQUEST))
            || shown(self.child(REVISE))
            || shown(self.child(SPEAK))
            || !shown(self.child(REPLY_TALK))
            || unsafe { GetWindowLongPtrW(self.child(REPLY_TALK), GWLP_USERDATA) } != -123
            || !text(self.child(HELP)).contains("Fixture question?")
            || unsafe { GetWindowLongPtrW(self.child(SEND), GWLP_USERDATA) } != -123
        {
            return Err(());
        }
        set(self.child(DELTA), "temporary");
        if self.prepare_voice(hotkey)
            || held != 2
            || !gate.question_pending()
            || !self.desktop.busy()
            || self.voice.is_some()
            || text(self.child(DELTA)) != "temporary"
            || text(self.child(REQUEST)) != original
        {
            return Err(());
        }
        self.steer_action(SEND, -122);
        if replies.try_recv().is_ok() || self.desktop.question.is_none() || self.clear_steering() {
            return Err(());
        }
        gate.resume_after_reply().map_err(|_| ())?;
        self.refresh();
        if !text(self.child(DELTA)).is_empty()
            || !text(self.child(HELP)).is_empty()
            || text(self.child(REQUEST)) != original
            || !shown(self.child(REQUEST))
            || shown(self.child(DELTA))
            || shown(self.child(REPLY_TALK))
        {
            return Err(());
        }
        control.boundary(true, false).map_err(|_| ())?;
        self.sync_steering();
        let ticket = control.status().1;
        if unsafe { GetWindowLongPtrW(self.child(REVISE), GWLP_USERDATA) } != ticket {
            return Err(());
        }
        control.request(ticket).map_err(|_| ())?;
        self.sync_steering();
        if unsafe { IsWindowEnabled(self.child(DELTA)).as_bool() } {
            return Err(());
        }
        control.stopped().map_err(|_| ())?;
        self.sync_steering();
        if self.steer_voice_ticket() != Some(ticket)
            || !text(self.child(HELP)).contains("Fixture")
            || !text(self.child(DELTA)).is_empty()
            || !unsafe { IsWindowEnabled(self.child(SEND)).as_bool() }
        {
            return Err(());
        }
        self.steer_voice = Some(ticket);
        self.voice = Some(Job::start(String::new(), |_, _| Ok("fake".into())).map_err(|_| ())?);
        self.refresh();
        self.finish_voice(Ok(replacement.into()));
        if text(self.child(DELTA)) != replacement
            || text(self.child(REQUEST)) != original
            || control.take_approved().map_err(|_| ())?.is_some()
        {
            return Err(());
        }
        let question = prompt(&t, replacement);
        if !question.contains(replacement) || !question.contains("Example") || question.contains(original) {
            return Err(());
        }
        self.steer_voice = Some(ticket + 1);
        self.voice = Some(Job::start(replacement.into(), |_, _| Ok("fake".into())).map_err(|_| ())?);
        self.finish_voice(Ok("late".into()));
        if text(self.child(DELTA)) != replacement || text(self.child(REQUEST)) != original {
            return Err(());
        }
        self.steer_action(SEND, ticket + 1);
        if control.status().0 != Phase::Editing {
            return Err(());
        }
        self.steer_voice = Some(ticket);
        self.voice = Some(Job::start(replacement.into(), |_, _| Ok("ignored".into())).map_err(|_| ())?);
        if !correction_caption(self.h) {
            return Err(());
        }
        emergency(self.h);
        self.collect_voice();
        self.sync_steering();
        if self.voice.is_some()
            || self.steer_voice.is_some()
            || self.desktop.busy()
            || gate.waiting()
            || self.steer_voice_ticket().is_some()
            || !text(self.child(DELTA)).is_empty()
            || !text(self.child(REQUEST)).is_empty()
            || text(self.child(STATUS)) != restart()
        {
            return Err(());
        }
        // A spoken request for guidance remains editable. Reviewing that
        // correction stops this session without resuming or starting another.
        let gate = Arc::new(Gate::default());
        let control = for_task(&job(Mode::Review, false), original, &t, &gate).ok_or(())?;
        let ticket = control.status().1;
        control.boundary(true, false).map_err(|_| ())?;
        control.request(ticket).map_err(|_| ())?;
        control.stopped().map_err(|_| ())?;
        set(self.child(REQUEST), original);
        self.desktop.pending = Some(Pending {
            steer: Some(control.clone()),
            gate: gate.clone(),
            since: Instant::now(),
            rx: mpsc::channel().1,
            reply: mpsc::channel().0,
            line: original.into(),
            log: String::new(),
            takeover: false,
            full_desktop: false,
            target_window: t.window,
        });
        self.sync_steering();
        self.steer_voice = Some(ticket);
        let question = "只教我怎么改为蓝色，不要操作";
        self.complete_dictation(Ok(question.into()));
        self.steer_action(SEND, ticket + 1);
        if control.status().0 != Phase::Editing
            || text(self.child(DELTA)) != question
            || text(self.child(REQUEST)) != original
        {
            return Err(());
        }
        self.steer_action(SEND, ticket);
        self.steer_action(SEND, ticket);
        if self.desktop.busy()
            || gate.waiting()
            || control.take_approved().is_ok()
            || !text(self.child(DELTA)).is_empty()
            || text(self.child(REQUEST)) != question
            || text(self.child(STATUS)) != guide_draft()
        {
            return Err(());
        }
        set(self.child(REQUEST), &before);
        self.refresh();
        Ok(())
    }
}
