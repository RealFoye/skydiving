//! Independent UIA-only jobs inside the writer window. All controls and
//! cursors belong to the UI thread. No modal review while any lane runs.
use super::*;
use freefall_windows::desktop::{
    lanes::{self as policy, Assignment, MAX},
    session::Context,
};
use windows::Win32::{System::Com::CoCreateGuid, UI::Input::KeyboardAndMouse::GetAsyncKeyState};

#[path = "writer_lane_cursor.rs"]
mod cursor;
#[path = "writer_lane_panel.rs"]
mod panel;
pub(in super::super) use panel::{actions, build, color, notification};
pub(super) const REVIEW_LIMIT: Duration = Duration::from_secs(50);
pub(in super::super) const TIMER: usize = 3;

// The real stop button must close the commit gate in its synchronous
// WM_COMMAND, without waiting for the posted UI redraw or a timer.
thread_local! {
    static ACTIVE:std::cell::RefCell<Option<(isize,LaneHandle)>>=const{std::cell::RefCell::new(None)};
}

pub(in super::super) fn emergency(owner: HWND) {
    ACTIVE.with(|cell| {
        if let Some((h, lane)) = cell.borrow().as_ref()
            && *h == owner.0 as isize
        {
            lane.stop_all();
        }
    });
}

// COLORREF uses BGR. The i-th review always matches the i-th pointer.
const COLORS: [COLORREF; MAX] = [COLORREF(0x00d35a24), COLORREF(0x00687504), COLORREF(0x00b84485)];

impl Request {
    /// May only wait at a protocol boundary, never with a UIA action claimed.
    pub(super) fn lane_checkpoint(&mut self) -> Result<(), Issue> {
        let Some(lane) = &self.lane else {
            return Ok(());
        };
        let when = Instant::now();
        while lane.paused() {
            if lane.stopped() || !self.gate.waiting() {
                return Err(Issue::Stale);
            }
            if when.elapsed() >= REVIEW_LIMIT {
                return Err(Issue::Timeout);
            }
            self.since = Instant::now();
            self.check_target()?;
            std::thread::sleep(Duration::from_millis(20));
        }
        if lane.stopped() || !self.gate.waiting() {
            return Err(Issue::Stale);
        }
        Ok(())
    }

    /// Called after resolving a real, live UIA action, never from model text.
    pub(super) fn lane_point(&self, context: &Context, action: &Action) -> Result<(), Issue> {
        if self.lane.is_none() {
            return Ok(());
        }
        if !matches!(action, Action::Click(_) | Action::SelectTab(_) | Action::Fill { .. }) || context.target != self.t
        {
            return Err(Issue::InvalidPlan);
        }
        let control = &context.controls[action.resolve(&context.controls)?];
        if !policy::control_allowed(&control.name, &control.id) {
            return Err(Issue::InvalidPlan);
        }
        self.lane_indicator(context, control.bounds)
    }

    pub(super) fn lane_indicator(&self, context: &Context, rect: [i32; 4]) -> Result<(), Issue> {
        let lane = self.lane.as_ref().ok_or(Issue::InvalidPlan)?;
        self.valid()?;
        // Only a safety inspection, no WGC. Hide the overlay when any
        // password or unsupported subtree might be under the badge.
        if !lane.paused() && WinAx::single()?.picture_safe(&self.t).is_ok() {
            self.valid()?;
            self.events
                .send(Event::LanePoint(Instant::now(), context.bounds, rect))
                .map_err(|_| Issue::Stale)?;
        }
        Ok(())
    }
}

fn still_bound(t: &Target) -> bool {
    let raw = probe::raw_window(probe::hwnd(t.window));
    !raw.iconic && identify(raw).as_ref() == Some(t)
}

struct Review {
    since: Instant,
    text: String,
}

struct Job {
    assignment: Assignment,
    handle: LaneHandle,
    rx: mpsc::Receiver<Event>,
    reply: mpsc::Sender<bool>,
    review: Option<Review>,
    cursor: Option<cursor::Pointer>,
    note: String,
    log: String,
    since: Instant,
    done: bool,
}

impl Job {
    fn title(&self) -> String {
        let t = &self.assignment.target;
        format!("[#{} · {} · {}]", self.handle.id(), t.image, t.title)
    }

    fn detail(&self) -> String {
        let title = self.title();
        let goal = &self.assignment.goal;
        let task = tr("本路任务", "Task");
        let content = match &self.review {
            Some(review) => format!(
                "{}\r\n{}\r\n\r\n{task} · {goal}",
                review.text.replace("\r\n", "\n").replace('\n', "\r\n"),
                tr(
                    "只批准这一步。目标应用可能立即提交内容。",
                    "Approve one step. The app may submit content immediately."
                )
            ),
            None => format!("{task} · {goal}\r\n{}\r\n{}", self.note, self.log),
        };
        format!("{title}  ·  {:X}\r\n{content}", self.assignment.target.window)
    }

    fn finish(&mut self, message: String) {
        self.done = true;
        self.review = None;
        self.cursor = None;
        self.note = message;
        self.handle.stop();
    }

    fn cancel(&mut self, message: &str) {
        if self.done {
            return;
        }
        let uncertain = self.handle.stop();
        // Wake a waiting worker. A denial never puts true on the channel.
        let _ = self.reply.send(false);
        self.finish(if uncertain {
            issue(Issue::Unconfirmed).into()
        } else {
            message.into()
        });
    }

    fn receive(&mut self, event: Event) {
        self.since = Instant::now();
        match event {
            Event::Progress(s) => self.note = s,
            Event::Receipt(s) | Event::Report(s) => {
                self.cursor = None;
                if self.log.len() + s.len() > 64_000 {
                    self.cancel(issue(Issue::Limit));
                    return;
                }
                self.log.push_str(&s);
                self.log.push_str("\r\n");
            }
            Event::LanePoint(at, frame, control) if at.elapsed() < Duration::from_millis(450) => {
                if !self.handle.paused() {
                    self.cursor = cursor::Pointer::at(&self.assignment.target, self.handle.id(), frame, control);
                }
            }
            Event::LanePoint(..) => {}
            Event::LanePreview(since, text) if self.review.is_none() && since.elapsed() < REVIEW_LIMIT => {
                self.review = Some(Review { since, text });
            }
            Event::Done(result) => self.finish(result.unwrap_or_else(|e| issue(e).into())),
            // A lane never requests a raw gesture or an unbound mark.
            Event::Guide(_)
            | Event::Mark(..)
            | Event::ClearMark
            | Event::Preview(_)
            | Event::Question(_)
            | Event::LanePreview(..)
            | Event::Contents(..)
            | Event::LocalOcr(_) => self.cancel(issue(Issue::InvalidPlan)),
        }
    }

    fn tick(&mut self, check_identity: bool) -> bool {
        if self.done {
            return false;
        }
        if self.handle.stopped() {
            self.cancel(tr("已停止", "Stopped"));
            return true;
        }
        if check_identity && !still_bound(&self.assignment.target) {
            self.cancel(issue(Issue::Stale));
            return true;
        }
        if self.since.elapsed() > Duration::from_secs(62)
            || self.review.as_ref().is_some_and(|r| r.since.elapsed() >= REVIEW_LIMIT)
        {
            self.cancel(issue(Issue::Timeout));
            return true;
        }
        let mut changed = false;
        for _ in 0..16 {
            match self.rx.try_recv() {
                Ok(event) => self.receive(event),
                Err(mpsc::TryRecvError::Empty) => break,
                Err(mpsc::TryRecvError::Disconnected) => self.cancel(issue(Issue::Unconfirmed)),
            }
            changed = true;
            if self.done {
                break;
            }
        }
        if let Some(pointer) = &mut self.cursor
            && (self.handle.paused() || !pointer.tick(&self.assignment.target))
        {
            self.cursor = None;
        }
        changed
    }
}

#[derive(Default)]
pub(super) struct Board {
    pub(super) open: bool,
    jobs: Vec<Job>,
    checked: [Option<Assignment>; MAX],
    selected: Option<usize>,
    serial: isize,
    ticket: Option<(isize, Instant)>,
    last_probe: Option<Instant>,
    last_paint: Option<Instant>,
}

impl Board {
    pub(super) fn busy(&self) -> bool {
        self.jobs.iter().any(|j| !j.done)
    }

    pub(super) fn cancel(&mut self) -> bool {
        let uncertain = self.jobs.first().is_some_and(|j| j.handle.stop_all());
        ACTIVE.with(|cell| {
            cell.replace(None);
        });
        self.ticket = None;
        for job in &mut self.jobs {
            job.cancel(tr("已停止", "Stopped"));
        }
        uncertain
    }

    fn reset(&mut self) {
        self.cancel();
        self.jobs.clear();
        self.checked = Default::default();
        self.selected = None;
        self.last_probe = None;
        self.last_paint = None;
    }

    /// Opening a card issues a one-use version for this particular review.
    /// No pending response is selected automatically as new work arrives.
    fn show(&mut self, i: usize) {
        self.ticket = None;
        self.selected = self.jobs.get(i).map(|_| i);
        if self
            .jobs
            .get(i)
            .is_some_and(|j| j.review.is_some() && !j.handle.paused() && !j.handle.stopped())
        {
            self.serial = self.serial.wrapping_add(1).max(1);
            self.ticket = Some((self.serial, Instant::now()));
        }
    }

    fn decide(&mut self, ticket: isize, approved: bool, actual: &str, bound: impl FnOnce(&Target) -> bool) {
        let Some((key, since)) = self.ticket else {
            return;
        };
        if ticket != key || (approved && since.elapsed() < Duration::from_millis(350)) {
            return;
        }
        self.ticket = None;
        let Some(job) = self.selected.and_then(|i| self.jobs.get_mut(i)) else {
            return;
        };
        if !approved {
            job.cancel(tr("已拒绝，本路结束。", "Denied. Task ended."));
            return;
        }
        if job.done
            || job.handle.paused()
            || job.handle.stopped()
            || job.detail() != actual
            || !bound(&job.assignment.target)
            || !job.review.as_ref().is_some_and(|r| r.since.elapsed() < REVIEW_LIMIT)
            || job.handle.approve().is_err()
            || job.reply.send(true).is_err()
        {
            job.cancel(issue(Issue::Stale));
            return;
        }
        job.review = None;
        job.cursor = None;
        job.since = Instant::now();
        job.note = tr("已批准，正在复查目标…", "Approved. Rechecking the target…").into();
    }

    fn tick(&mut self) -> bool {
        let check = self.last_probe.is_none_or(|t| t.elapsed() >= Duration::from_millis(30));
        let mut redraw = self
            .last_paint
            .is_none_or(|t| t.elapsed() >= Duration::from_millis(200));
        if check {
            self.last_probe = Some(Instant::now());
        }
        for (i, job) in self.jobs.iter_mut().enumerate() {
            if job.tick(check) {
                redraw = true;
                if self.selected == Some(i) && job.review.is_none() {
                    self.ticket = None;
                }
            }
        }
        if redraw {
            self.last_paint = Some(Instant::now());
        }
        redraw
    }
}

impl Drop for Board {
    fn drop(&mut self) {
        self.cancel();
    }
}

/// A short-lived, input-free watchdog checks **only** Esc and owner focus.
/// A single Esc already stops the whole batch, including a double tap.
/// No hooks, key logging, or polling when no task is running.
fn watch(owner: isize, handles: Vec<LaneHandle>) -> Result<(), Issue> {
    std::thread::Builder::new()
        .name("window-stop".into())
        .spawn(move || {
            while !handles.iter().all(LaneHandle::stopped) {
                // SAFETY: no pointer arguments. No key other than Esc is queried.
                if unsafe { GetForegroundWindow().0 as isize != owner || GetAsyncKeyState(VK_ESCAPE.0 as i32) < 0 } {
                    handles[0].stop_all();
                    // Wake the owner to dismiss overlays even if its timer
                    // message would otherwise be coalesced with other work.
                    unsafe {
                        let _ = PostMessageW(Some(probe::hwnd(owner)), WM_TIMER, WPARAM(TIMER), LPARAM(0));
                    }
                    break;
                }
                std::thread::sleep(Duration::from_millis(6));
            }
        })
        .map(|_| ())
        .map_err(|_| Issue::Unavailable)
}

fn batch_id() -> Result<String, Issue> {
    // SAFETY: use a fresh local identifier unrelated to user or window data.
    Ok(format!("{:?}", unsafe { CoCreateGuid() }.map_err(|_| Issue::Unavailable)?).to_ascii_lowercase())
}

fn prepare(owner: isize, assignment: Assignment, handle: &LaneHandle) -> (Request, Job) {
    let (events, rx) = mpsc::channel();
    let (reply, answers) = mpsc::channel();
    let request = Request {
        citation: None,
        steer: None,
        lane: Some(handle.clone()),
        auto_actions: false,
        full_authority: false,
        takeover: false,
        read_after: false,
        baseline: None,
        source: None,
        after: None,
        mode: Mode::Review,
        owner,
        t: assignment.target.clone(),
        gate: handle.gate().clone(),
        started_at: Instant::now(),
        since: Instant::now(),
        events,
        reply: answers,
    };
    let job = Job {
        assignment,
        handle: handle.clone(),
        rx,
        reply,
        review: None,
        cursor: None,
        note: tr("正在启动…", "Starting…").into(),
        log: String::new(),
        since: Instant::now(),
        done: false,
    };
    (request, job)
}

/// Production-only entry. Test fixtures never initialize a watcher, inspect
/// a real target, open a pipe, install hooks or send provider requests.
impl Window {
    fn launch_lanes(&mut self, assignments: Vec<Assignment>) -> Result<(), Issue> {
        policy::validate(&assignments)?;
        let owner = self.h.0 as isize;
        if self.desktop.busy()
            || self.editor.busy()
            || self.voice.is_some()
            || !self.desktop.parallel()
            || unsafe { GetForegroundWindow() } != self.h
            || !assignments.iter().all(|a| still_bound(&a.target))
        {
            return Err(Issue::Stale);
        }
        let handles = LaneHandle::group_of(batch_id()?, assignments.len())?;
        let mut workers = Vec::new();
        let mut jobs = Vec::new();
        for (assignment, handle) in assignments.into_iter().zip(&handles) {
            let (mut request, job) = prepare(owner, assignment, handle);
            request.full_authority = self.prefs.full_authority_v1;
            workers.push((
                request,
                Work::Session {
                    setup: Setup {
                        provider: self.prefs.provider,
                        model: self.prefs.model.clone(),
                        key: self.active_key.clone(),
                    },
                    goal: job.assignment.goal.clone(),
                    mode: Mode::Review,
                    pictures: false,
                },
            ));
            jobs.push(job);
        }
        watch(owner, handles.clone())?;
        for (request, work) in workers {
            if let Err(e) = request.spawn(work) {
                handles[0].stop_all();
                return Err(e);
            }
        }
        ACTIVE.with(|cell| {
            cell.replace(Some((owner, handles[0].clone())));
        });
        self.desktop.lanes.jobs = jobs;
        Ok(())
    }
}
