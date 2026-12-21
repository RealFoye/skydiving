//! Private, task-scoped /v1/session for the Windows GUI. All UIA and WGC
//! objects live on the desktop worker. An I/O failure is terminal: never
//! silently switch planners or replay an operation after a lost receipt.
use super::*;
use freefall_client_core::{
    lines::Line,
    protocol::{Mode as WireMode, WireCommand},
    session::window::{Guide, LaneTag, Update, WindowClient},
};
use freefall_windows::{
    desktop::{
        ocr,
        session::{Approved, Context, Proposed, View, dimensions},
    },
    portable::SessionWorker,
    win::{capture::WindowSnapshot, ocr::Reader},
};
use windows::Win32::UI::WindowsAndMessaging::{GUITHREADINFO, GetGUIThreadInfo, GetWindowThreadProcessId};

type Link = WindowClient<SessionWorker>;

// The private session uses the same planner as Mac 37e. The older
// proposal-by-proposal compatibility endpoint has its own negotiated limits.
const SESSION_ACTIONS: usize = 60;
pub(super) const SESSION_DURATION: Duration = Duration::from_secs(900);

struct Observation {
    ax: WinAx,
    view: View,
    jpeg: Option<Vec<u8>>,
}

pub(super) struct Reviewed {
    token: Approved,
    // Visual gestures bind the exact window image as well as the UIA tree.
    image: Option<Vec<u8>>,
}

impl Reviewed {
    pub(super) fn check(self, request: &Request, action: &Action) -> Result<(), Issue> {
        let context = request.context()?;
        self.token.consume(&context, action)?;
        if let Some(image) = self.image {
            let next = request.picture(&context)?;
            if image != next {
                return Err(Issue::Stale);
            }
        }
        request.valid()
    }
}

impl Request {
    pub(super) fn context_with(&self, controls: Vec<desktop::Control>) -> Result<Context, Issue> {
        self.valid()?;
        let h = probe::hwnd(self.t.window);
        let raw = probe::raw_window(h);
        if raw.iconic || identify(raw.clone()).as_ref() != Some(&self.t) {
            return Err(Issue::Stale);
        }
        let mut info = GUITHREADINFO {
            cbSize: std::mem::size_of::<GUITHREADINFO>() as u32,
            ..Default::default()
        };
        // SAFETY: only handle identities from this specific target thread.
        unsafe {
            let thread = GetWindowThreadProcessId(h, None);
            if thread == 0 || GetGUIThreadInfo(thread, &mut info).is_err() {
                return Err(Issue::Stale);
            }
        }
        let context = Context {
            target: self.t.clone(),
            bounds: raw.bounds,
            foreground: unsafe { GetForegroundWindow() }.0 as isize,
            thread_focus: [info.hwndFocus, info.hwndActive, info.hwndCaret].map(|w| w.0 as isize),
            controls,
        };
        self.valid()?;
        Ok(context)
    }

    fn context(&self) -> Result<Context, Issue> {
        self.valid()?;
        self.context_with(WinAx::single()?.controls(&self.t)?)
    }

    pub(super) fn checked_controls(&self, context: &Context) -> Result<WinAx, Issue> {
        self.valid()?;
        let mut ax = WinAx::single()?;
        ax.picture_safe(&self.t)?;
        self.valid()?;
        if self.context_with(ax.controls(&self.t)?)? != *context {
            return Err(Issue::Stale);
        }
        Ok(ax)
    }

    pub(super) fn check_pixels(&self, context: &Context) -> Result<(), Issue> {
        self.checked_controls(context).map(drop)
    }

    fn snapshot(&self, context: &Context) -> Result<WindowSnapshot, Issue> {
        let size = dimensions(context.bounds)?;
        self.check_pixels(context)?;
        let frame = WindowWatcher::open(&self.t)
            .and_then(|w| w.snapshot(size))
            .map_err(|_| Issue::NoFrame)?;
        // The stream is already closed. No recognition or sharing before
        // checking the entire subtree and window binding a second time.
        self.check_pixels(context)?;
        Ok(frame)
    }

    fn picture(&self, context: &Context) -> Result<Vec<u8>, Issue> {
        self.snapshot(context)?.jpeg().map_err(|_| Issue::NoFrame)
    }

    fn recognize(
        &self,
        view: &View,
        frame: &WindowSnapshot,
        reader: &Reader,
    ) -> Result<Option<Vec<ocr::Evidence>>, Issue> {
        self.valid()?;
        let rows = frame.recognize(reader, || self.gate.waiting() && self.since.elapsed() < LIMIT);
        // Recognition can outlive a cancellation or a focus change. Discard
        // both the pixels and the text if the observation is no longer safe.
        self.check_pixels(&view.context)?;
        Ok(rows)
    }

    /// Separate, explicitly authorized read-only command. No planner,
    /// no JPEG, no selection or transfer handle, no instruction parser.
    pub(super) fn local_ocr(&mut self) -> Outcome {
        self.progress(tr("正在核对本机识字范围…", "Checking the window for local OCR…"))?;
        let context = self.context()?;
        let size = dimensions(context.bounds)?;
        let view = View::new(context, size)?;
        if !ocr::sparse(view.elements.len()) {
            return Ok(tr(
                "窗口有可用控件，请用「读内容」。未采集画面。",
                "Controls are available. Use Read text. No image captured.",
            )
            .into());
        }
        let unavailable = tr(
            "本机中英文识字不可用。请检查 Windows 识字语言包和应用支持。",
            "Local OCR unavailable. Check Windows OCR languages and app support.",
        );
        let Some(reader) = Reader::installed() else {
            return Ok(unavailable.into());
        };
        self.progress(tr(
            "正在本机识别所选窗口的文字…",
            "Recognizing text in this window locally…",
        ))?;
        let frame = self.snapshot(&view.context)?;
        let Some(rows) = self.recognize(&view, &frame, &reader)? else {
            return Ok(unavailable.into());
        };
        if rows.is_empty() {
            return Err(Issue::NoContent);
        }
        let text = rows.iter().map(ocr::Evidence::text).collect::<Vec<_>>().join("\r\n");
        self.valid()?;
        self.events.send(Event::LocalOcr(text)).map_err(|_| Issue::Stale)?;
        Ok(tr(
            "本机识字完成，请核对原文。可点「清除」。",
            "Local OCR complete. Check the original. Choose Clear to discard.",
        )
        .into())
    }

    fn publish(&mut self, client: &mut Link, pictures: bool) -> Result<Observation, Issue> {
        self.progress(tr("正在核对选定窗口…", "Checking the selected window…"))?;
        let mut ax = WinAx::single()?;
        let controls = self.observe(&mut ax, None, false)?;
        let context = self.context_with(controls)?;
        let frame = ocr::shared_frame(pictures, || self.snapshot(&context))?;
        let size = match &frame {
            Some(frame) => frame.size(),
            None => dimensions(context.bounds)?,
        };
        let mut view = View::new(context, size)?;
        let jpeg = if let Some(frame) = frame {
            let data = frame.jpeg().map_err(|_| Issue::NoFrame)?;
            if ocr::sparse(view.elements.len())
                && let Some(reader) = Reader::installed()
            {
                self.check_pixels(&view.context)?;
                if let Some(rows) = self.recognize(&view, &frame, &reader)?
                    && view.add_ocr(rows)
                {
                    ocr::require_review(&mut self.mode, &mut self.auto_actions);
                }
            }
            Some(data)
        } else if view.elements.is_empty() {
            return Err(Issue::Missing);
        } else {
            None
        };
        self.valid()?;
        // Do not even send a revised snapshot to the private worker before
        // checking the unfiltered UIA tree. This path never requests pixels.
        if self
            .steer
            .as_ref()
            .is_some_and(|state| state.status().0 == steer::Phase::Submitting || state.revised())
        {
            self.checked_controls(&view.context)?;
        }
        client
            .observe(size, view.elements.clone(), jpeg.as_deref())
            .map_err(|_| Issue::InvalidPlan)?;
        Ok(Observation { ax, view, jpeg })
    }

    fn verify_observation(&self, obs: &Observation, action: &Action) -> Result<Context, Issue> {
        self.valid()?;
        let now = self.context()?;
        if now != obs.view.context {
            return Err(Issue::Stale);
        }
        if let Action::Gesture(g) = action {
            let Some(expected) = obs.jpeg.as_ref() else {
                return Err(Issue::NoFrame);
            };
            g.events(now.bounds)?;
            if self.picture(&now)? != *expected {
                return Err(Issue::Stale);
            }
        } else {
            let i = action.resolve(&now.controls)?;
            if self.steer.as_ref().is_some_and(|s| s.revised()) {
                self.checked_controls(&now)?;
                let entry = &now.controls[i];
                if entry.name.trim().is_empty()
                    || !desktop::lanes::control_allowed(&entry.name, &entry.id)
                    || policy::is_high_risk_label(&entry.name)
                    || policy::is_high_risk_label(&entry.id)
                    || matches!(action, Action::Fill {value,..} if policy::is_high_risk_label(value))
                {
                    return Err(Issue::InvalidPlan);
                }
            }
            obs.ax.live(i, &self.t, &now.controls[i], None)?;
        }
        self.valid()?;
        Ok(now)
    }

    fn review(&mut self, obs: &Observation, action: &Action, summary: &str) -> Result<Reviewed, Issue> {
        let context = self.verify_observation(obs, action)?;
        self.lane_point(&context, action)?;
        let mut image = None;
        let description = match action {
            Action::Click(n) => format!("{}「{n}」", tr("点击", "Click ")),
            Action::SelectTab(n) => format!("{}「{n}」", tr("切换标签", "Switch tab ")),
            Action::Fill { field, value } => format!(
                "{}「{field}」\n{}「{value}」",
                tr("空白输入框", "Empty field "),
                tr("填入", "Fill ")
            ),
            Action::Gesture(g) => {
                image = Some(obs.jpeg.clone().ok_or(Issue::NoFrame)?);
                let detail = match g {
                    Gesture::Point([x, y]) => format!("{} ({x}, {y})", tr("点击", "Click")),
                    Gesture::Drag([x, y], [u, v]) => format!("{} ({x}, {y}) → ({u}, {v})", tr("拖动", "Drag")),
                    Gesture::Stroke(path) => format!("{} · {}", tr("连续一笔，点数", "One stroke, points"), path.len()),
                    Gesture::Scroll([x, y], dy) => format!("{} ({x}, {y}) · {dy}", tr("滚动", "Scroll")),
                    Gesture::Key(_) => return Err(Issue::InvalidPlan),
                };
                if let Some(rect) = g.preview_box(context.bounds)? {
                    self.events
                        .send(Event::Mark(rect, detail.clone()))
                        .map_err(|_| Issue::Stale)?;
                }
                format!(
                    "{detail}\n{}",
                    tr(
                        "以上为千分比坐标。将临时切换到所选窗口，使用一次实体鼠标操作。请松开组合键。",
                        "Coordinates are per thousand. This briefly activates the window for one pointer action. Release modifiers."
                    )
                )
            }
            _ => return Err(Issue::InvalidPlan),
        };
        let proposed = Proposed::new(context, action.clone());
        let description = if summary.is_empty() {
            description
        } else {
            if summary.chars().count() > 2400 || !desktop::clean(&summary.replace(['\n', '\r', '\t'], " ")) {
                return Err(Issue::InvalidPlan);
            }
            format!(
                "{description}\n\n{} \n{summary}",
                tr("共享会话的核对信息", "Session review")
            )
        };
        self.confirm(description)?;
        let token = proposed.approve(&self.verify_observation(obs, action)?)?;
        Ok(Reviewed { token, image })
    }

    fn needs_local_review(&self, obs: &Observation, action: &Action) -> Result<bool, Issue> {
        if self.lane.is_some() || matches!(action, Action::Gesture(_)) {
            return Ok(true);
        }
        let controls = &obs.view.context.controls;
        let control = &controls[action.resolve(controls)?];
        Ok(policy::needs_confirmation(
            self.mode,
            self.auto_actions,
            action,
            self.after.as_ref(),
            self.source.is_some(),
        ) || policy::is_high_risk_label(&control.id)
            || policy::is_high_risk_label(&control.name))
    }

    fn show_session_text(&self, text: &str) -> Result<(), Issue> {
        if text.trim().is_empty() {
            return Ok(());
        }
        if text.chars().count() > 8000 || !desktop::clean(&text.replace(['\n', '\r', '\t'], " ")) {
            return Err(Issue::InvalidPlan);
        }
        self.events
            .send(Event::Report(format!(
                "{}\r\n{}",
                tr("模型回复 · 请核对实际结果", "Model reply · check the result"),
                text.replace("\r\n", "\n").replace('\n', "\r\n")
            )))
            .map_err(|_| Issue::Stale)
    }

    fn present_guide(
        &self,
        watch: &mut guidance::Watch,
        obs: &Observation,
        command: &WireCommand,
        verb: &str,
    ) -> Result<(), Issue> {
        let shape = if verb == "draw" {
            Some(Guide::parse(&command.line).ok_or(Issue::InvalidPlan)?)
        } else {
            None
        };
        let context = &obs.view.context;
        if shape == Some(Guide::Clear) {
            return watch.present(self, context, None, shape, None);
        }
        let (anchor, binding) = if let Some(el) = &command.element {
            let i = obs.view.index(el.n)?;
            let control = &context.controls[i];
            let previous = obs.ax.live(i, &self.t, control, None)?;
            (guidance::Anchor::Control(control.bounds), Some((i, previous)))
        } else {
            let point = command.target.ok_or(Issue::Missing)?;
            if shape.is_some() || !point.x.is_finite() || !point.y.is_finite() {
                return Err(Issue::InvalidPlan);
            }
            let published = obs.jpeg.as_ref().ok_or(Issue::NoFrame)?;
            if self.picture(context)? != *published {
                return Err(Issue::Stale);
            }
            (
                guidance::Anchor::Pixel(obs.view.size, [point.x as i64, point.y as i64]),
                None,
            )
        };
        watch.present(self, context, Some(anchor), shape, binding)
    }

    fn point(&self, obs: &Observation, command: &WireCommand) -> Result<(), Issue> {
        let context = self.context()?;
        if context != obs.view.context {
            return Err(Issue::Stale);
        }
        let rect = if let Some(el) = &command.element {
            let i = obs.view.index(el.n)?;
            let c = &context.controls[i];
            obs.ax.live(i, &self.t, c, None)?;
            c.bounds
        } else {
            let p = command.target.ok_or(Issue::Missing)?;
            if obs.jpeg.is_none() || !p.x.is_finite() || !p.y.is_finite() {
                return Err(Issue::NoFrame);
            }
            // A password edit could have appeared since this guide was planned.
            self.check_pixels(&context)?;
            gesture::guide_box(obs.view.normalized(p.x as i64, p.y as i64)?, context.bounds)?
        };
        self.valid()?;
        if self.lane.is_some() {
            if command.target.is_some() || command.element.is_none() {
                return Err(Issue::InvalidPlan);
            }
            return self.lane_indicator(&context, rect);
        }
        self.events
            .send(Event::Mark(
                rect,
                tr("仅作指引，没有点击。", "Guide only. Nothing was clicked.").into(),
            ))
            .map_err(|_| Issue::Stale)
    }

    pub(super) fn shared_session(&mut self, setup: Setup, goal: &str, pictures: bool) -> Outcome {
        self.progress(tr("正在启动本机共享会话…", "Starting a private session…"))?;
        if self.lane.is_some() && (pictures || self.mode != Mode::Review || self.takeover) {
            return Err(Issue::InvalidPlan);
        }
        if self.steer.is_some()
            && (self.lane.is_some()
                || self.mode != Mode::Review
                || pictures
                || self.auto_actions
                || self.takeover
                || self.source.is_some()
                || self.after.is_some()
                || self.read_after
                || self.baseline.is_some())
        {
            return Err(Issue::InvalidPlan);
        }
        let pipe = SessionWorker::start(&setup, pictures)?;
        let mode = if self.mode == Mode::Guide {
            WireMode::Guide
        } else {
            WireMode::Background
        };
        let mut client = if let Some(lane) = &self.lane {
            let window = format!("{}-{}-{}", self.t.pid, self.t.window, self.t.created);
            let tag = LaneTag::new(lane.id(), &self.t.image, lane.group(), &window).map_err(|_| Issue::InvalidPlan)?;
            WindowClient::begin_lane(pipe, tag)
        } else if pictures
            && self.takeover
            && self.mode != Mode::Guide
            && self.steer.is_none()
            && self.citation.is_none()
            && Link::painting_request(&self.t.image, goal)
        {
            WindowClient::begin_painting(pipe, &self.t.image)
        } else if self.mode != Mode::Guide {
            WindowClient::begin_interactive(pipe, &self.t.image, pictures, self.steer.is_some())
        } else if self.mode == Mode::Guide && !self.takeover {
            WindowClient::begin_guide(pipe, &self.t.image, pictures)
        } else {
            WindowClient::begin(pipe, &self.t.image, mode, pictures)
        }
        .map_err(|_| Issue::NoBrain)?;
        let result = self.drive_session(&mut client, goal, pictures);
        client.stop();
        result
    }

    fn drive_session(&mut self, client: &mut Link, goal: &str, pictures: bool) -> Outcome {
        let nonce = self.citation.as_ref().map(|_| citation::nonce()).transpose()?;
        if nonce.is_some()
            && (self.lane.is_some()
                || self.mode == Mode::Guide
                || self.steer.is_some()
                || self.source.is_some()
                || self.read_after
                || self.citation != CitedDocument::parse(goal))
        {
            return Err(Issue::InvalidPlan);
        }
        let start = Instant::now();
        let mut last = Instant::now();
        let mut obs = None;
        let mut approval = None;
        let mut completed = Vec::<Action>::new();
        let mut steps = 0;
        let mut guides = guidance::Watch::default();
        loop {
            guides.tick(self)?;
            if self.lane.as_ref().is_some_and(LaneHandle::paused) && obs.is_some() {
                // No outstanding permit, action or review may cross this
                // boundary. The server also requires a fresh UIA observation.
                client.pause(true).map_err(|_| Issue::Stale)?;
                self.lane_checkpoint()?;
                let fresh = self.publish(client, false)?;
                if obs
                    .as_ref()
                    .is_none_or(|before: &Observation| before.view.context != fresh.view.context)
                {
                    return Err(Issue::Stale);
                }
                obs = Some(fresh);
                client.pause(false).map_err(|_| Issue::Stale)?;
                last = Instant::now();
            }
            self.lane_checkpoint()?;
            if start.elapsed() > SESSION_DURATION || last.elapsed() > Duration::from_secs(55) {
                return Err(Issue::Timeout);
            }
            if self.since.elapsed() > Duration::from_secs(4) {
                self.progress(tr("会话正在规划，按停止可中断…", "Planning. Choose Stop to interrupt…"))?;
            }
            if !self.gate.waiting() {
                return Err(Issue::Stale);
            }
            if self
                .steer
                .as_ref()
                .is_some_and(|s| s.status().0 == steer::Phase::Stopping)
            {
                if pictures
                    || steps != 0
                    || !completed.is_empty()
                    || approval.is_some()
                    || obs.is_none()
                    || self.after.is_some()
                {
                    return Err(Issue::Stale);
                }
                let delta = self.steer_delta(client)?;
                let fresh = self.publish(client, false)?;
                if self.context()? != fresh.view.context {
                    return Err(Issue::Stale);
                }
                self.steer_resume(client, &delta)?;
                obs = Some(fresh);
                last = Instant::now();
                continue;
            }
            let Some(event) = client
                .poll(Duration::from_millis(20))
                .map_err(|reason| match reason.as_str() {
                    "search_scope" => Issue::SearchScope,
                    "read_only" => Issue::ReadOnly,
                    "duplicate_destination" => Issue::DuplicateDestination,
                    "missing_effect" => Issue::MissingEffect,
                    "source_missing" => Issue::SourceMissing,
                    "question_timeout" => Issue::Timeout,
                    "question_cancelled" => Issue::Stale,
                    _ => Issue::Model,
                })?
            else {
                continue;
            };
            self.lane_checkpoint()?;
            self.valid()?;
            if let Some(s) = &self.steer {
                s.boundary(client.can_steer(), !matches!(event, Update::Ready | Update::Progress))?;
            }
            last = Instant::now();
            match event {
                Update::Ready => {
                    obs = Some(self.publish(client, pictures)?);
                    if let (Some(cite), Some(id)) = (&self.citation, &nonce) {
                        client.lookup(&cite.lookup, id).map_err(|_| Issue::InvalidPlan)?;
                    } else {
                        client.task(goal).map_err(|_| Issue::InvalidPlan)?;
                    }
                    self.progress(tr("正在分析任务…", "Analyzing the task…"))?;
                }
                Update::Progress => {}
                Update::Say(text) => self.show_session_text(&text)?,
                Update::Question(q) => {
                    if self.lane.is_some() || self.mode == Mode::Guide || approval.is_some() || obs.is_none() {
                        return Err(Issue::InvalidPlan);
                    }
                    // Dispose of the old view before pausing. A channel made
                    // just for this prompt cannot answer a later approval.
                    drop(obs.take());
                    let waiting = Instant::now();
                    let deadline = client.answer_deadline(&q).ok_or(Issue::Stale)?;
                    let reply = self.ask_detail(&q.prompt, q.timeout_s, start, deadline)?;
                    client.answer(&q, &reply).map_err(|_| Issue::Stale)?;
                    self.answered_after(waiting.elapsed())?;
                    obs = Some(self.publish(client, pictures)?);
                    self.progress(tr(
                        "已收到回答，已重新检查窗口。",
                        "Reply received. Window checked again.",
                    ))?;
                    last = Instant::now();
                }
                Update::Review(r) => {
                    if self.mode == Mode::Guide {
                        return Err(Issue::ReadOnly);
                    }
                    let source = obs.as_ref().ok_or(Issue::Stale)?;
                    let line = client
                        .operation(r.operation.as_deref().ok_or(Issue::InvalidPlan)?)
                        .map_err(|_| Issue::InvalidPlan)?;
                    let action = source.view.resolve(&line)?;
                    if completed.len() >= SESSION_ACTIONS {
                        return Err(Issue::Limit);
                    }
                    if completed.contains(&action) {
                        return Err(Issue::Repeated);
                    }
                    match self.review(source, &action, &r.summary) {
                        Ok(token) => {
                            if last.elapsed().as_secs_f64() >= r.countdown_s {
                                return Err(Issue::Timeout);
                            }
                            approval = Some(token);
                            client.confirm(&r.confirm_id, true).map_err(|_| Issue::Stale)?;
                            last = Instant::now();
                        }
                        Err(e) => {
                            let _ = client.confirm(&r.confirm_id, false);
                            return Err(e);
                        }
                    }
                }
                Update::Execute {
                    command,
                    line,
                    approved,
                } => {
                    steps += 1;
                    if steps > 60 || approved != approval.is_some() {
                        return Err(Issue::Limit);
                    }
                    let current = obs.as_mut().ok_or(Issue::Stale)?;
                    let mut refresh = false;
                    match line {
                        Line::NoInput { ref verb } => {
                            if self.mode == Mode::Guide && matches!(verb.as_str(), "draw" | "point") {
                                if let Err(e) = self.present_guide(&mut guides, current, &command, verb) {
                                    let _ = client.finish(&command.cmd_id, false);
                                    return Err(e);
                                }
                            } else if verb == "point" {
                                self.point(current, &command)?
                            }
                            if verb == "done"
                                && self.citation.is_none()
                                && let Some((_, tail)) = command.line.split_once(' ')
                                && let Ok(s) = serde_json::from_str::<String>(tail.trim())
                            {
                                self.show_session_text(&s)?;
                            }
                        }
                        Line::Wait { ms } => {
                            let until = Instant::now() + Duration::from_millis(ms);
                            while Instant::now() < until {
                                guides.tick(self)?;
                                self.lane_checkpoint()?;
                                if !self.gate.waiting() {
                                    return Err(Issue::Stale);
                                }
                                std::thread::sleep(Duration::from_millis(15));
                            }
                            refresh = true;
                        }
                        _ => {
                            if self.mode == Mode::Guide || completed.len() >= SESSION_ACTIONS {
                                return Err(Issue::Limit);
                            }
                            let action = current.view.resolve(&line)?;
                            if completed.contains(&action) {
                                return Err(Issue::Repeated);
                            }
                            self.verify_observation(current, &action)?;
                            let mut review = approval.take();
                            if review.is_none() && self.needs_local_review(current, &action)? {
                                review = Some(self.review(current, &action, "")?);
                            }
                            if last.elapsed() > Duration::from_secs(68) {
                                return Err(Issue::Timeout);
                            }
                            let result = match &action {
                                Action::Gesture(g) => self.gesture_with_review(g, "", review),
                                _ => self.apply_with_review(
                                    &mut current.ax,
                                    &current.view.context.controls,
                                    &action,
                                    review,
                                ),
                            };
                            let note = match result {
                                Ok(s) => s,
                                Err(e) => {
                                    let _ = client.finish(&command.cmd_id, false);
                                    return Err(e);
                                }
                            };
                            completed.push(action);
                            self.completed(completed.len(), &note)?;
                            refresh = true;
                        }
                    }
                    client.finish(&command.cmd_id, true).map_err(|_| Issue::Unconfirmed)?;
                    self.lane_checkpoint()?;
                    if refresh {
                        guides = guidance::Watch::default();
                        obs = Some(self.publish(client, pictures)?)
                    }
                    last = Instant::now();
                }
                Update::Done => {
                    guides.finish(self)?;
                    if let Some(id) = nonce {
                        let current = obs.ok_or(Issue::Stale)?;
                        if approval.is_some() || self.context()? != current.view.context {
                            return Err(Issue::Stale);
                        }
                        return self.save_citation(&id, client.source_excerpt().ok_or(Issue::SourceMissing)?);
                    }
                    return Ok(tr(
                        "共享会话已结束，请核对上方记录。",
                        "Session ended. Check the record above.",
                    )
                    .into());
                }
            }
        }
    }
}
