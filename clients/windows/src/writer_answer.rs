//! One held button, one already-visible clarification, one text channel.
//! Neither an approval sender nor the ordinary request dispatcher is used.
use super::*;
use freefall_client_core::session::window::Question;
use freefall_windows::{
    desktop::reply::{Handling, handling},
    speech::{PREVIEW, Stage},
};
use steer::{DELTA, REPLY_TALK};

#[derive(Clone)]
pub(in super::super) struct Recording {
    gate: Arc<Gate>,
    ticket: isize,
    until: Instant,
    owner: isize,
    target: Target,
    focus: u64,
    task_edits: u64,
    reply_edits: u64,
}

impl Recording {
    fn same(&self, now: &Self) -> bool {
        self.ticket == now.ticket
            && self.until == now.until
            && self.owner == now.owner
            && self.target == now.target
            && self.focus == now.focus
            && self.task_edits == now.task_edits
            && self.reply_edits == now.reply_edits
            && Arc::ptr_eq(&self.gate, &now.gate)
            && self.gate.question_pending()
            && Instant::now() < self.until
    }
}

fn invalid() -> &'static str {
    tr(
        "回答未发送。请用一行普通文字，最多 1000 字，不含特殊空格或隐藏字符。",
        "Reply not sent. Use one line of up to 1,000 characters without special spaces or hidden characters.",
    )
}

fn private() -> &'static str {
    tr(
        "回答未发送。请勿提供密码、密钥或验证码。请改用不含敏感信息的回答。",
        "Reply not sent. Never share passwords, keys or codes. Answer without sensitive information.",
    )
}

fn check() -> &'static str {
    tr(
        "未发送。请核对答框，再点「回答并继续」。",
        "Not sent. Check the answer and choose Reply and resume.",
    )
}

fn failure(reason: Failure) -> &'static str {
    match reason {
        Failure::Cancelled => tr(
            "听写已取消，仍可手动回答。",
            "Dictation cancelled. You can still type your reply.",
        ),
        Failure::Changed => tr(
            "问题、窗口或输入已变化，未发送语音回答。",
            "The question, window or input changed. No voice reply sent.",
        ),
        Failure::Device | Failure::Missing => tr(
            "本机语音不可用，请手动回答。",
            "Local speech is unavailable. Type your reply.",
        ),
        Failure::Nothing | Failure::Timeout | Failure::Decode => tr(
            "未能确认语音内容。请手动回答或重新按住回答。",
            "No clear transcript. Type your reply or hold to try again.",
        ),
    }
}

impl Window {
    fn reply_foreground(&self) -> bool {
        unsafe {
            GetForegroundWindow() == self.h
                && IsWindowVisible(self.h).as_bool()
                && IsWindowVisible(self.child(DELTA)).as_bool()
                && IsWindowVisible(self.child(REPLY_TALK)).as_bool()
                && IsWindowEnabled(self.child(DELTA)).as_bool()
        }
    }

    // Recheck the complete selected identity at admission and delivery.
    // During capture only the owning UI and its immutable ticket are polled.
    fn reply_scope(&self, active: impl FnOnce(&Target) -> bool) -> Option<Recording> {
        let q = self.desktop.question.as_ref()?;
        let p = self.desktop.pending.as_ref()?;
        if !self.desktop.open
            || self.desktop.parallel()
            || self.scope.open
            || self.folded
            || self.settings
            || self.recording
            || self.editor.busy()
            || self.steer_voice.is_some()
            || q.ticket >= 0
            || p.target_window != q.target.window
            || !p.gate.question_pending()
            || unsafe { GetWindowLongPtrW(self.child(REPLY_TALK), GWLP_USERDATA) } != q.ticket
            || self.chosen_target() != Some(&q.target)
            || p.line != text(self.child(REQUEST))
            || unsafe { GetWindowTextLengthW(self.child(DELTA)) } != 0
            || Instant::now() >= q.until
        {
            return None;
        }
        let scope = Recording {
            gate: p.gate.clone(),
            ticket: q.ticket,
            until: q.until,
            owner: self.h.0 as isize,
            target: q.target.clone(),
            focus: APP_FOCUS_CHANGES.get(),
            task_edits: ROUTE_EDITS.get(),
            reply_edits: REPLY_EDITS.get(),
        };
        (active(&q.target)
            && scope.focus == APP_FOCUS_CHANGES.get()
            && scope.task_edits == ROUTE_EDITS.get()
            && scope.reply_edits == REPLY_EDITS.get()
            && p.gate.question_pending()
            && Instant::now() < q.until)
            .then_some(scope)
    }

    pub(in super::super) fn prepare_reply_voice(&mut self) -> bool {
        if self.voice.is_some()
            || self.reply_voice.is_some()
            || self.desktop.question.is_none()
            || !self.reply_foreground()
            || !unsafe { IsWindowEnabled(self.child(REPLY_TALK)).as_bool() }
        {
            return false;
        }
        if unsafe { GetWindowTextLengthW(self.child(DELTA)) } != 0 {
            self.status(tr(
                "已保留答框中的文字。请直接修改，或清空后再按住回答。",
                "Kept your text. Edit the answer or clear the box before dictating.",
            ));
            return false;
        }
        self.reply_voice = self.reply_scope(|t| steer::target_current(t) && self.reply_foreground());
        if self.reply_voice.is_none() {
            self.status(failure(Failure::Changed));
            return false;
        }
        true
    }

    pub(in super::super) fn reply_live(&self) -> bool {
        self.reply_voice.as_ref().is_some_and(|bound| {
            self.reply_scope(|_| self.reply_foreground())
                .is_some_and(|now| bound.same(&now))
        })
    }

    pub(in super::super) fn can_preview_answer(&self, words: &str) -> bool {
        self.desktop
            .pending
            .as_ref()
            .zip(self.desktop.question.as_ref())
            .is_some_and(|(p, q)| handling(&p.line, &q.prompt, words) == Handling::Answer)
    }

    pub(in super::super) fn reply_escape(&mut self, down: bool) {
        if let Some(q) = self.desktop.question.as_ref() {
            if !down {
                self.desktop.reply_escape = false;
                return;
            }
            if self.desktop.reply_escape {
                return;
            }
            if self.reply_voice.as_ref().is_some_and(|voice| voice.ticket == q.ticket) {
                // The timer may see Esc before WM_KEYDOWN. The held key cannot
                // cancel both the recording and the underlying question.
                self.desktop.reply_escape = true;
                self.finish_voice(Err(Failure::Cancelled));
                return;
            }
        }
        if down {
            self.cancel_current();
        }
    }

    pub(in super::super) fn finish_spoken_reply(&mut self, result: Result<String, Failure>, elapsed: bool) {
        let preview = result
            .as_ref()
            .ok()
            .filter(|_| elapsed)
            .and_then(|s| self.caption.reply_elapsed(Some(s)));
        self.finish_answer(result, preview, |win, t| {
            win.reply_foreground() && steer::target_current(t) && win.reply_foreground()
        });
    }

    fn finish_answer(
        &mut self,
        result: Result<String, Failure>,
        preview: Option<Duration>,
        active: impl FnOnce(&Self, &Target) -> bool,
    ) {
        let Some(bound) = self.reply_voice.take() else { return };
        let final_only = self
            .close_voice()
            .is_some_and(|job| job.stage == Stage::Review && job.original.is_empty());
        self.refresh();
        let words = match result {
            Err(reason) => {
                self.status(failure(reason));
                return;
            }
            Ok(words) => words,
        };
        if !final_only || self.reply_scope(|t| active(self, t)).is_none_or(|c| !bound.same(&c)) {
            self.status(failure(Failure::Changed));
            return;
        }
        let Some(answer) = Question::reply_text(&words) else {
            self.status(invalid());
            return;
        };
        if self
            .desktop
            .pending
            .as_ref()
            .zip(self.desktop.question.as_ref())
            .is_some_and(|(p, q)| handling(&p.line, &q.prompt, answer) == Handling::Private)
        {
            self.status(private());
            return;
        }
        if preview.is_some_and(|time| time >= PREVIEW) && self.can_preview_answer(answer) {
            self.send_answer(bound.ticket, answer, true);
        } else {
            // Edit, a clipped or unavailable caption, uncertainty, or a
            // sensitive response can only prepare a local, editable draft.
            set(self.child(DELTA), answer);
            self.status(check());
        }
    }

    pub(super) fn submit_question(&mut self, ticket: isize) {
        let Some(q) = self.desktop.question.as_ref() else {
            return;
        };
        if q.ticket != ticket
            || self.folded
            || self.voice.is_some()
            || self.reply_voice.is_some()
            || unsafe { GetForegroundWindow() } != self.h
        {
            return;
        }
        self.send_answer(ticket, &text(self.child(DELTA)), false);
    }

    // The only output here is a String to the existing one-question channel.
    // All subsequent approvals remain separate and require a fresh observation.
    fn send_answer(&mut self, ticket: isize, words: &str, automatic: bool) {
        let Some(q) = self.desktop.question.as_ref() else {
            return;
        };
        if q.ticket != ticket || ticket >= 0 || self.voice.is_some() || self.reply_voice.is_some() {
            return;
        }
        let Some(answer) = Question::reply_text(words) else {
            self.status(invalid());
            return;
        };
        let original = text(self.child(REQUEST));
        match handling(&original, &q.prompt, answer) {
            Handling::Invalid => return self.status(invalid()),
            Handling::Private => return self.status(private()),
            Handling::Check if automatic => return self.status(check()),
            _ => {}
        }
        if q.until <= Instant::now()
            || self
                .desktop
                .pending
                .as_ref()
                .is_none_or(|p| p.line != original || p.target_window != q.target.window || !p.gate.question_pending())
            || q.answer.send(answer.to_owned()).is_err()
        {
            self.end_desktop();
            return;
        }
        self.desktop.question = None;
        set(self.child(DELTA), "");
        let log = self
            .desktop
            .pending
            .as_mut()
            .map(|p| {
                p.since = Instant::now();
                p.log.clone()
            })
            .unwrap_or_default();
        set(self.child(HELP), &log);
        self.refresh();
        self.status(tr("正在重新核对窗口…", "Checking the selected window again…"));
    }

    // Hidden controls and a synthetic final only. No device, target probe,
    // provider, real approval or visible caption is used by the offline check.
    pub(in super::super) fn check_reply_voice(&mut self) -> Result<(), ()> {
        let before = text(self.child(REQUEST));
        let original = "画一个圈";
        let target = Target {
            window: 17,
            pid: 23,
            created: 7,
            title: "Fixture".into(),
            image: "example.exe".into(),
        };
        if self.desktop.busy() || !self.replace_targets([target.clone()]) {
            return Err(());
        }
        unsafe {
            SendMessageW(self.child(TARGET), CB_SETCURSEL, Some(WPARAM(0)), None);
        }
        let gate = Arc::new(Gate::default());
        gate.reserve_question().map_err(|_| ())?;
        let (answer, answers) = mpsc::channel();
        let (reply, approvals) = mpsc::channel();
        let ticket = -234;
        set(self.child(REQUEST), original);
        self.desktop.pending = Some(Pending {
            steer: None,
            gate: gate.clone(),
            since: Instant::now(),
            rx: mpsc::channel().1,
            reply,
            line: original.into(),
            log: String::new(),
            takeover: false,
            full_desktop: false,
            target_window: target.window,
        });
        self.show_question(QuestionSlot {
            ticket,
            target,
            prompt: "什么颜色？".into(),
            until: Instant::now() + Duration::from_secs(60),
            answer,
        });
        for raw in ["a\u{a0}b", "a\u{2060}b", "123456"] {
            set(self.child(DELTA), raw);
            self.send_answer(ticket, raw, false);
            if text(self.child(DELTA)) != raw || self.reply_scope(|_| true).is_some() || answers.try_recv().is_ok() {
                return Err(());
            }
        }
        set(self.child(DELTA), "");
        let begin = |win: &mut Self| -> Result<(), ()> {
            let binding = win.reply_scope(|_| true).ok_or(())?;
            let mut job = Job::start(String::new(), |_, _| Ok("蓝色".into())).map_err(|_| ())?;
            let start = Instant::now();
            while job.stage != Stage::Review {
                if start.elapsed() > Duration::from_secs(2) {
                    return Err(());
                }
                let _ = job.poll();
                std::thread::sleep(Duration::from_millis(1));
            }
            win.reply_voice = Some(binding);
            win.voice = Some(job);
            win.refresh();
            Ok(())
        };
        begin(self)?;
        self.reply_escape(true);
        self.reply_escape(true);
        self.reply_escape(false);
        if !gate.question_pending() || self.voice.is_some() || self.reply_voice.is_some() {
            return Err(());
        }
        begin(self)?;
        set(self.child(DELTA), "手动修改");
        self.finish_answer(Ok("蓝色".into()), Some(PREVIEW), |_, _| true);
        if text(self.child(DELTA)) != "手动修改" {
            return Err(());
        }
        set(self.child(DELTA), "");
        begin(self)?;
        self.finish_answer(Ok("蓝色".into()), None, |_, _| true);
        if text(self.child(DELTA)) != "蓝色" || answers.try_recv().is_ok() {
            return Err(());
        }
        set(self.child(DELTA), "");
        for case in 0..5 {
            begin(self)?;
            let bound = self.reply_voice.as_mut().ok_or(())?;
            match case {
                0 => bound.ticket -= 1,
                1 => bound.focus = bound.focus.wrapping_add(1),
                2 => bound.until = Instant::now(),
                3 => bound.target.created += 1,
                _ => {}
            }
            self.finish_answer(Ok("蓝色".into()), Some(PREVIEW), |_, _| case != 4);
            if !text(self.child(DELTA)).is_empty() || answers.try_recv().is_ok() {
                return Err(());
            }
        }
        begin(self)?;
        self.finish_answer(Ok("蓝色".into()), Some(PREVIEW), |_, _| true);
        self.send_answer(ticket, "second", false);
        if answers.try_recv().as_deref() != Ok("蓝色")
            || answers.try_recv().is_ok()
            || approvals.try_recv().is_ok()
            || self.desktop.question.is_some()
            || text(self.child(REQUEST)) != original
        {
            return Err(());
        }
        gate.resume_after_reply().map_err(|_| ())?;
        self.end_desktop();
        self.replace_targets([]);
        set(self.child(REQUEST), &before);
        Ok(())
    }
}
