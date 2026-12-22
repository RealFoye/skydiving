//! Single, private Guide sessions only. The worker owns the UIA proof.
//! The UI owns all HWNDs and never receives an input capability or a raw
//! command. Losing either side of the lease hides the mark permanently.
use super::*;
use desktop::guide::{self, Bounds, Plan};
use desktop::session::Context;
use freefall_client_core::session::window::Guide;
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::rc::Rc;
use std::sync::{Mutex, OnceLock, Weak};
use windows::Win32::Foundation::POINT;
use windows::Win32::UI::HiDpi::{
    DPI_AWARENESS_CONTEXT, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, GetDpiForWindow, SetThreadDpiAwarenessContext,
};

#[path = "writer_guide_paint.rs"]
mod paint;

const LIFE: Duration = Duration::from_secs(3);
const CHECK: Duration = Duration::from_millis(150);
const FRESH: Duration = Duration::from_millis(400);
const LIMIT_MARKS: usize = 8;

pub(super) enum Anchor {
    Control(Bounds),
    Pixel([u32; 2], [i64; 2]),
}

impl Anchor {
    fn resolve(&self, frame: Bounds, dpi: u32) -> Option<Bounds> {
        match self {
            Self::Control(rect) => guide::valid_anchor(frame, *rect).then_some(*rect),
            Self::Pixel(size, at) => guide::pixel(frame, *size, *at, dpi),
        }
    }
}

// COM references stay on the observing worker throughout this lease.
type Binding = (usize, windows::Win32::UI::Accessibility::IUIAutomationElement);

impl Request {
    /// Reuse the same privacy and visibility checks for the existing local
    /// Guide. Keep non-Guide preview markers separate from drawing.
    pub(super) fn local_pointer(
        &self,
        context: Option<&Context>,
        rect: Bounds,
        binding: Option<Binding>,
        detail: String,
    ) -> Result<(), Issue> {
        if self.mode != Mode::Guide {
            return self.events.send(Event::Mark(rect, detail)).map_err(|_| Issue::Stale);
        }
        let mut watch = Watch::default();
        watch.present(
            self,
            context.ok_or(Issue::Stale)?,
            Some(Anchor::Control(rect)),
            None,
            binding,
        )?;
        self.events.send(Event::Report(detail)).map_err(|_| Issue::Stale)?;
        watch.finish(self)
    }
}

#[derive(Default)]
pub(super) struct Watch(Option<Lease>);

struct Lease {
    context: Context,
    controls: Vec<Binding>,
    checked: Arc<Mutex<Instant>>,
    since: Instant,
}

impl Lease {
    fn verify(&self, request: &Request) -> Result<(), Issue> {
        let started = Instant::now();
        // The raw subtree must still be non-sensitive. Also compare the
        // actual UIA objects, not just replacement controls of equal size.
        let current = request.checked_controls(&self.context)?;
        for (i, prior) in &self.controls {
            let row = self.context.controls.get(*i).ok_or(Issue::Stale)?;
            current.live(*i, &request.t, row, Some(prior))?;
        }
        request.valid()?;
        if started.elapsed() >= FRESH {
            return Err(Issue::Stale);
        }
        *self.checked.lock().map_err(|_| Issue::Stale)? = started;
        Ok(())
    }
}

fn allowed(mode: Mode, lane: bool, takeover: bool) -> bool {
    mode == Mode::Guide && !lane && !takeover
}

impl Watch {
    pub(super) fn tick(&mut self, request: &Request) -> Result<(), Issue> {
        let Some(lease) = &self.0 else { return Ok(()) };
        if lease.since.elapsed() >= LIFE {
            self.0 = None;
            return Ok(());
        }
        if lease.checked.lock().map_err(|_| Issue::Stale)?.elapsed() >= CHECK {
            // Full raw subtree, including protected and unknown descendants
            // that were excluded from the *actionable* element table.
            lease.verify(request)?;
        }
        Ok(())
    }

    pub(super) fn finish(&mut self, request: &Request) -> Result<(), Issue> {
        while self.0.is_some() {
            self.tick(request)?;
            if !request.gate.waiting() {
                return Err(Issue::Stale);
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        Ok(())
    }

    pub(super) fn present(
        &mut self,
        request: &Request,
        context: &Context,
        anchor: Option<Anchor>,
        shape: Option<Guide>,
        binding: Option<Binding>,
    ) -> Result<(), Issue> {
        if !allowed(request.mode, request.lane.is_some(), request.takeover)
            || context.target != request.t
            || context.foreground != request.owner
        {
            return Err(Issue::InvalidPlan);
        }
        request.valid()?;
        let (reply, result) = mpsc::channel();
        let drawing = if shape == Some(Guide::Clear) && anchor.is_none() {
            self.0 = None;
            None
        } else {
            let anchor = anchor.ok_or(Issue::Missing)?;
            if self.0.as_ref().is_some_and(|old| &old.context != context) {
                return Err(Issue::Stale);
            }
            let now = Instant::now();
            let lease = self.0.get_or_insert_with(|| Lease {
                context: context.clone(),
                controls: Vec::new(),
                checked: Arc::new(Mutex::new(now)),
                since: now,
            });
            if let Some((i, prior)) = binding {
                if !lease.controls.iter().any(|(prior_index, _)| *prior_index == i) {
                    if lease.controls.len() >= LIMIT_MARKS {
                        return Err(Issue::Limit);
                    }
                    lease.controls.push((i, prior));
                }
            } else if shape.is_some() {
                return Err(Issue::Missing);
            }
            lease.verify(request)?;
            lease.since = Instant::now();
            Some(Drawing {
                target: request.t.clone(),
                owner: request.owner,
                frame: context.bounds,
                checked: Arc::downgrade(&lease.checked),
                anchor,
                shape,
            })
        };
        request
            .events
            .send(Event::Guide(Box::new(Proposal {
                gate: Arc::clone(&request.gate),
                drawing,
                sent: Instant::now(),
                reply,
            })))
            .map_err(|_| Issue::Stale)?;
        let start = Instant::now();
        loop {
            self.tick(request)?;
            if !request.gate.waiting() || start.elapsed() > Duration::from_secs(2) {
                return Err(Issue::Stale);
            }
            match result.recv_timeout(Duration::from_millis(20)) {
                Ok(true) => {
                    if let Some(lease) = &self.0 {
                        lease.verify(request)?;
                    }
                    return request.valid();
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {}
                _ => return Err(Issue::Stale),
            }
        }
    }
}

struct Drawing {
    target: Target,
    owner: isize,
    frame: Bounds,
    checked: Weak<Mutex<Instant>>,
    anchor: Anchor,
    shape: Option<Guide>,
}

pub(super) struct Proposal {
    gate: Arc<Gate>,
    drawing: Option<Drawing>,
    sent: Instant,
    reply: mpsc::Sender<bool>,
}

impl Proposal {
    pub(super) fn display(self, panel: &mut Panel, owner: HWND) -> bool {
        let result = self.apply(panel, owner);
        if !result || self.reply.send(true).is_err() {
            panel.guides.clear();
            return false;
        }
        true
    }

    fn apply(&self, panel: &mut Panel, owner: HWND) -> bool {
        let Some(p) = &panel.pending else { return false };
        if !Arc::ptr_eq(&p.gate, &self.gate)
            || !self.gate.waiting()
            || panel.parallel()
            || p.takeover
            || self.sent.elapsed() >= Duration::from_secs(2)
            || panel.guide_focus != APP_FOCUS_CHANGES.get()
        {
            return false;
        }
        let Some(d) = &self.drawing else {
            panel.guides.clear();
            return true;
        };
        if d.target.window != p.target_window || d.owner != owner.0 as isize {
            return false;
        }
        panel.guides.retain(Overlay::visible);
        if panel.guides.len() >= LIMIT_MARKS {
            return false;
        }
        let Some(overlay) = Overlay::show(d, &self.gate) else {
            return false;
        };
        panel.guides.push(overlay);
        true
    }
}

// UIA and DWM use physical pixels. Keep mixed-DPI awareness local to our
// calls. A change of monitor or scale invalidates this observation.
struct Physical(DPI_AWARENESS_CONTEXT);
impl Physical {
    fn enter() -> Option<Self> {
        // SAFETY: thread local, restored on all exit paths.
        let previous = unsafe { SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) };
        (!previous.0.is_null()).then(|| Self(previous))
    }
}
impl Drop for Physical {
    fn drop(&mut self) {
        unsafe {
            let _ = SetThreadDpiAwarenessContext(self.0);
        }
    }
}

pub(super) fn excluded(h: HWND) -> bool {
    let mut value = 0;
    // SAFETY: only called on live, process-owned layered windows.
    unsafe { GetWindowDisplayAffinity(h, &mut value).is_ok() && value == WDA_EXCLUDEFROMCAPTURE.0 }
}

fn as_rect([left, top, right, bottom]: Bounds) -> RECT {
    RECT {
        left,
        top,
        right,
        bottom,
    }
}

fn rect(r: RECT) -> Bounds {
    [r.left, r.top, r.right, r.bottom]
}

fn monitor_contains(plan: Plan) -> bool {
    // SAFETY: the monitor is queried for geometry only, no pixels.
    unsafe {
        let m = MonitorFromRect(&as_rect(plan.anchor), MONITOR_DEFAULTTONULL);
        let mut info = MONITORINFO {
            cbSize: std::mem::size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        if m.0.is_null() || !GetMonitorInfoW(m, &mut info).as_bool() {
            return false;
        }
        let [l, t, r, b] = rect(info.rcMonitor);
        [plan.anchor, plan.area]
            .iter()
            .all(|&[x, y, z, w]| x >= l && y >= t && z <= r && w <= b)
    }
}

fn owned(h: HWND) -> bool {
    MARKS.with(|marks| marks.borrow().contains_key(&(h.0 as isize)))
}

// Enumerate top-level handles only. A bounded screen-space visibility
// check complements hit testing, which skips e.g. disabled windows.
struct Above {
    target: HWND,
    plan: Plan,
    found: bool,
    budget: u16,
}

impl Above {
    fn visit(&mut self, h: HWND, bounds: impl FnOnce() -> Result<Option<Bounds>, ()>) -> bool {
        if self.found || self.budget == 0 {
            return false;
        }
        self.budget -= 1;
        if h == self.target {
            self.found = true;
            return false;
        }
        match bounds() {
            Err(()) => false,
            Ok(Some(b)) => !self.plan.blocked(b),
            Ok(None) => true,
        }
    }
}

unsafe extern "system" fn above(h: HWND, param: LPARAM) -> windows::core::BOOL {
    // SAFETY: LPARAM is our stack-local state for this synchronous
    // EnumWindows call. No window messages carry or accept this pointer.
    let scan = unsafe { &mut *(param.0 as *mut Above) };
    let keep = scan.visit(h, || unsafe {
        if !IsWindow(Some(h)).as_bool() {
            return Err(());
        }
        if owned(h) || !IsWindowVisible(h).as_bool() || IsIconic(h).as_bool() {
            return Ok(None);
        }
        let mut bounds = RECT::default();
        GetWindowRect(h, &mut bounds).map_err(|_| ())?;
        Ok(Some(rect(bounds)))
    });
    windows::core::BOOL::from(keep)
}

fn exposed(target: HWND, pid: u32, plan: Plan) -> bool {
    // SAFETY: read only geometry and visibility above this exact HWND.
    // No other window titles, accessible objects or pixels. The callback
    // returns FALSE for both success and rejection, so only its explicit
    // found bit can authorize rendering.
    unsafe {
        let mut scan = Above {
            target,
            plan,
            found: false,
            budget: 1024,
        };
        let _ = EnumWindows(Some(above), LPARAM(&mut scan as *mut Above as isize));
        if !scan.found {
            return false;
        }
        for [l, t, r, b] in [plan.anchor, plan.area] {
            for (x, y) in [
                (l, t),
                (l, b - 1),
                (r - 1, t),
                (r - 1, b - 1),
                (l + (r - l) / 2, t + (b - t) / 2),
            ] {
                let hit = WindowFromPhysicalPoint(POINT { x, y });
                if !owned(hit) && (GetAncestor(hit, GA_ROOT) != target || probe::pid_of(hit) != pid) {
                    return false;
                }
            }
        }
    }
    true
}

struct State {
    plan: Plan,
    target: Target,
    owner: isize,
    checked: Weak<Mutex<Instant>>,
    gate: Arc<Gate>,
    since: Instant,
    image: paint::Image,
    focus: u64,
    painted: Cell<bool>,
    retired: Cell<bool>,
}

impl State {
    fn current(&self) -> bool {
        !self.retired.get()
            && self.gate.waiting()
            && self.since.elapsed() < LIFE
            && self.focus == APP_FOCUS_CHANGES.get()
            && self
                .checked
                .upgrade()
                .is_some_and(|beat| beat.try_lock().is_ok_and(|t| t.elapsed() < FRESH))
    }

    fn safe(&self, h: HWND) -> bool {
        if !self.current() || !excluded(h) {
            return false;
        }
        let Some(_scope) = Physical::enter() else { return false };
        let target = probe::hwnd(self.target.window);
        if probe::pid_of(target) != self.target.pid || probe::start_time(self.target.pid) != Some(self.target.created) {
            return false;
        }
        let raw = probe::raw_window(target);
        let mut bounds = RECT::default();
        // SAFETY: compare live identities, geometry and z-order, never
        // raise the target or switch the foreground window.
        unsafe {
            !raw.iconic
                && raw.bounds == self.plan.frame
                && self
                    .target
                    .allowed(identify(raw).as_ref(), GetForegroundWindow().0 as isize, self.owner)
                && GetDpiForWindow(h) == self.plan.dpi
                && GetWindowRect(h, &mut bounds).is_ok()
                && rect(bounds) == self.plan.area
                && monitor_contains(self.plan)
                && exposed(target, self.target.pid, self.plan)
                && self.current()
        }
    }

    fn retire(&self, h: HWND) {
        self.retired.set(true);
        unsafe {
            let _ = KillTimer(Some(h), 1);
            let _ = ShowWindow(h, SW_HIDE);
        }
    }
}

thread_local! {
    static MARKS: RefCell<HashMap<isize,Rc<State>>> = RefCell::new(HashMap::new());
}

extern "system" fn window_proc(h: HWND, message: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    // No user data pointers in window messages. Release the map borrow
    // before calling any API that might synchronously re-enter this proc.
    let state = || MARKS.with(|marks| marks.borrow().get(&(h.0 as isize)).cloned());
    unsafe {
        match message {
            WM_MOUSEACTIVATE => LRESULT(MA_NOACTIVATE as isize),
            WM_NCHITTEST => LRESULT(HTTRANSPARENT as isize),
            WM_ERASEBKGND => LRESULT(1),
            WM_PRINT | WM_PRINTCLIENT => LRESULT(0),
            WM_TIMER | WM_DPICHANGED | WM_DISPLAYCHANGE | WM_CLOSE => {
                if let Some(mark) = state()
                    && (message != WM_TIMER || !mark.safe(h))
                {
                    mark.retire(h);
                }
                LRESULT(0)
            }
            WM_PAINT => {
                let mut ps = PAINTSTRUCT::default();
                let dc = BeginPaint(h, &mut ps);
                let mark = state();
                let ok = mark.as_ref().is_some_and(|s| s.current() && s.image.copy_to(dc));
                let _ = EndPaint(h, &ps);
                if let Some(mark) = mark {
                    mark.painted.set(ok);
                    if !ok {
                        mark.retire(h);
                    }
                }
                LRESULT(0)
            }
            _ => DefWindowProcW(h, message, wp, lp),
        }
    }
}

pub(super) struct Overlay(HWND);

impl Overlay {
    fn hidden(at: [i32; 2]) -> Option<Self> {
        // SAFETY: a private process class, initially hidden. No window text,
        // hooks, focus changes, global input, clipboard or taskbar entry.
        unsafe {
            let instance = GetModuleHandleW(None).ok()?;
            let name = w!("Skydiving.Guide");
            static REGISTERED: OnceLock<bool> = OnceLock::new();
            if !REGISTERED.get_or_init(|| {
                RegisterClassW(&WNDCLASSW {
                    hInstance: instance.into(),
                    lpszClassName: name,
                    lpfnWndProc: Some(window_proc),
                    ..Default::default()
                }) != 0
            }) {
                return None;
            }
            let h = CreateWindowExW(
                WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST,
                name,
                w!(""),
                WS_POPUP,
                at[0],
                at[1],
                1,
                1,
                None,
                None,
                Some(instance.into()),
                None,
            )
            .ok()?;
            let overlay = Self(h);
            SetLayeredWindowAttributes(h, paint::KEY, 255, LWA_ALPHA | LWA_COLORKEY).ok()?;
            Some(overlay)
        }
    }

    fn show(d: &Drawing, gate: &Arc<Gate>) -> Option<Self> {
        let _scope = Physical::enter()?;
        let [l, t, r, b] = d.anchor.resolve(d.frame, 96)?;
        let overlay = Self::hidden([l.checked_add(r)? / 2, t.checked_add(b)? / 2])?;
        let h = overlay.0;
        // SAFETY: all operations on the hidden owned window below use a
        // validated, bounded local plan. Fail closed before the first show.
        unsafe {
            let dpi = GetDpiForWindow(h);
            let anchor = d.anchor.resolve(d.frame, dpi)?;
            let (plan, image) = paint::prepare(d.frame, anchor, d.shape.as_ref(), dpi)?;
            let [x, y, right, bottom] = plan.area;
            SetWindowPos(h, None, x, y, right - x, bottom - y, SWP_NOACTIVATE | SWP_NOZORDER).ok()?;
            SetWindowDisplayAffinity(h, WDA_EXCLUDEFROMCAPTURE).ok()?;
            let state = Rc::new(State {
                plan,
                image,
                target: d.target.clone(),
                owner: d.owner,
                checked: d.checked.clone(),
                focus: APP_FOCUS_CHANGES.get(),
                gate: Arc::clone(gate),
                since: Instant::now(),
                painted: Cell::new(false),
                retired: Cell::new(false),
            });
            MARKS.with(|marks| marks.borrow_mut().insert(h.0 as isize, state.clone()));
            if !state.safe(h) || SetTimer(Some(h), 1, 45, None) == 0 {
                return None;
            }
            SetWindowPos(
                h,
                Some(HWND_TOPMOST),
                x,
                y,
                0,
                0,
                SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW,
            )
            .ok()?;
            let _ = InvalidateRect(Some(h), None, false);
            if !UpdateWindow(h).as_bool() || !state.painted.get() || !overlay.visible() || !state.safe(h) {
                return None;
            }
            Some(overlay)
        }
    }

    pub(super) fn visible(&self) -> bool {
        unsafe { IsWindowVisible(self.0).as_bool() }
    }
}

impl Drop for Overlay {
    fn drop(&mut self) {
        // SAFETY: owned and destroyed on the same UI thread.
        unsafe {
            let _ = KillTimer(Some(self.0), 1);
            let _ = ShowWindow(self.0, SW_HIDE);
            let _ = DestroyWindow(self.0);
        }
        MARKS.with(|marks| marks.borrow_mut().remove(&(self.0.0 as isize)));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const FRAME: Bounds = [-600, -300, 600, 300];
    const ANCHOR: Bounds = [-60, -24, 60, 24];

    fn fixture() -> Target {
        Target {
            window: 1,
            pid: 2,
            created: 3,
            title: "Fixture".into(),
            image: "Fixture.exe".into(),
        }
    }

    #[test]
    fn visibility_requires_the_target_before_an_unknown_or_covered_window() {
        let target = probe::hwnd(123);
        let other = probe::hwnd(124);
        let plan = Plan::new(FRAME, ANCHOR, guide::Kind::Box, 96).unwrap();
        let new = || Above {
            target,
            plan,
            found: false,
            budget: 3,
        };
        let mut good = new();
        assert!(good.visit(other, || Ok(None)));
        assert!(good.visit(other, || Ok(Some([60, -24, 90, 24]))));
        assert!(!good.visit(target, || panic!("must stop at the bound target")));
        assert!(good.found);
        let mut missing = new();
        for _ in 0..3 {
            assert!(missing.visit(other, || Ok(None)));
        }
        assert!(!missing.visit(target, || Ok(None)));
        assert!(!missing.found);
        for invalid in [Err(()), Ok(Some([12, 2, 13, 3])), Ok(Some([-61, -20, -59, -19]))] {
            let mut blocked = new();
            assert!(!blocked.visit(other, || invalid));
            assert!(!blocked.found);
        }
    }

    #[test]
    fn only_single_guide_without_takeover() {
        for mode in [Mode::Guide, Mode::Review, Mode::AutoFill] {
            for lane in [false, true] {
                for takeover in [false, true] {
                    assert_eq!(allowed(mode, lane, takeover), mode == Mode::Guide && !lane && !takeover);
                }
            }
        }
    }

    #[test]
    fn invalid_geometry_cannot_allocate_a_paint_surface() {
        for bad in [
            [-601, -24, 60, 24],
            [-60, -301, 60, 24],
            [-60, -24, 601, 24],
            [-60, -24, 60, 301],
            [0, 0, 0, 0],
        ] {
            assert!(Anchor::Control(bad).resolve(FRAME, 96).is_none());
            assert!(paint::prepare(FRAME, bad, None, 96).is_none());
        }
        assert!(paint::prepare(FRAME, ANCHOR, Some(&Guide::Clear), 96).is_none());
        assert!(paint::prepare(FRAME, ANCHOR, None, 0).is_none());
        assert!(paint::prepare(FRAME, ANCHOR, None, u32::MAX).is_none());
    }

    #[test]
    fn check_must_be_recent_and_owned_by_this_guide() {
        let (plan, image) = paint::prepare(FRAME, ANCHOR, None, 96).unwrap();
        let checked = Arc::new(Mutex::new(Instant::now()));
        let mut state = State {
            plan,
            image,
            target: fixture(),
            owner: 0,
            checked: Arc::downgrade(&checked),
            focus: APP_FOCUS_CHANGES.get(),
            gate: Arc::new(Gate::default()),
            since: Instant::now(),
            painted: Cell::new(false),
            retired: Cell::new(false),
        };
        assert!(state.current());
        *checked.lock().unwrap() = Instant::now() - FRESH;
        assert!(!state.current());
        *checked.lock().unwrap() = Instant::now();
        state.since = Instant::now() - LIFE;
        assert!(!state.current());
        state.since = Instant::now();
        assert!(state.current());
        state.focus = state.focus.wrapping_add(1);
        assert!(!state.current());
        state.focus = APP_FOCUS_CHANGES.get();
        state.gate.cancel();
        assert!(!state.current());
        state.gate = Arc::new(Gate::default());
        drop(checked);
        assert!(!state.current());
    }

    #[test]
    fn clear_cannot_acknowledge_another_session_or_an_expired_request() {
        let (reply, _) = mpsc::channel();
        let (_, rx) = mpsc::channel();
        let gate = Arc::new(Gate::default());
        let mut panel = Panel {
            guide_focus: APP_FOCUS_CHANGES.get(),
            pending: Some(Pending {
                steer: None,
                gate: gate.clone(),
                since: Instant::now(),
                rx,
                reply: reply.clone(),
                line: String::new(),
                log: String::new(),
                takeover: false,
                full_desktop: false,
                target_window: 1,
            }),
            ..Default::default()
        };
        let mut proposal = Proposal {
            gate: Arc::new(Gate::default()),
            drawing: None,
            sent: Instant::now(),
            reply,
        };
        assert!(!proposal.apply(&mut panel, HWND::default()));
        proposal.gate = gate.clone();
        proposal.sent = Instant::now() - Duration::from_secs(2);
        assert!(!proposal.apply(&mut panel, HWND::default()));
        proposal.sent = Instant::now();
        assert!(proposal.apply(&mut panel, HWND::default()));
        gate.cancel();
        assert!(!proposal.apply(&mut panel, HWND::default()));
    }

    #[test]
    fn hidden_no_activation_click_through_and_no_capture_fallback() {
        let _scope = Physical::enter().expect("per-monitor DPI");
        let overlay = Overlay::hidden([0, 0]).unwrap();
        let h = overlay.0;
        // SAFETY: only an invisible, owned HWND. Never call show(), safe(),
        // exposed(), enumerate windows, access any app, or read screen pixels.
        unsafe {
            let style = GetWindowLongPtrW(h, GWL_EXSTYLE) as u32;
            let expected = (WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST).0;
            assert_eq!(style & expected, expected);
            assert!(!overlay.visible());
            assert_eq!(GetWindowTextLengthW(h), 0);
            assert_eq!(
                SendMessageW(h, WM_NCHITTEST, None, None),
                LRESULT(HTTRANSPARENT as isize)
            );
            assert_eq!(
                SendMessageW(h, WM_MOUSEACTIVATE, None, None),
                LRESULT(MA_NOACTIVATE as isize)
            );
            assert!(!excluded(h));
            let set = SetWindowDisplayAffinity(h, WDA_EXCLUDEFROMCAPTURE).is_ok();
            let verified = excluded(h);
            println!("hidden capture exclusion: set={set} verified={verified}");
            assert!(!verified || set);
            if set {
                SetWindowDisplayAffinity(h, WDA_NONE).unwrap();
                assert!(!excluded(h));
            }
            assert!(!overlay.visible());
            drop(overlay);
            assert!(!IsWindow(Some(h)).as_bool());
        }
    }
}
