//! The desktop worker and the native button contend for the same transition.
//! The lock never spans a call into Win32, a provider or a transport.
use super::{Gate, Issue, Target, guide_request, lanes, policy, route};
use std::sync::{
    Arc, Mutex, MutexGuard,
    atomic::{AtomicIsize, Ordering},
};
use std::time::{Duration, Instant};

const LIMIT: Duration = Duration::from_secs(75);

/// A revision must be one independent, plain-text goal for the existing window.
/// No app routing, public search workflow, visual takeover or results handoff.
pub fn suitable(text: &str) -> bool {
    text.chars().take(1801).count() <= 1800
        && lanes::independent_with_limit(text, 1800)
        && !text.chars().any(|c| matches!(c, '\u{2060}'..='\u{206f}'))
        && !route::requested_open(text)
        && !guide_request::requested(text)
        && !guide_request::unbound_follow_up(text)
        && !policy::is_high_risk_label(text)
        && lanes::control_allowed(text, "")
        && crate::research::suggest(text).is_none()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Phase {
    Waiting,
    Offered,
    Stopping,
    Editing,
    Confirming,
    Approved,
    Submitting,
    Locked,
    Failed,
}

impl Phase {
    pub fn pending(self) -> bool {
        matches!(
            self,
            Self::Stopping | Self::Editing | Self::Confirming | Self::Approved | Self::Submitting
        )
    }
}

struct State {
    ticket: isize,
    phase: Phase,
    started: Option<Instant>,
    revised: bool,
    amendment: Option<String>,
}

fn next_ticket() -> isize {
    static VERSION: AtomicIsize = AtomicIsize::new(1);
    VERSION.fetch_add(1, Ordering::Relaxed)
}

pub struct Control {
    state: Mutex<State>,
    gate: Arc<Gate>,
    pub target: Target,
}

impl Control {
    pub fn new(target: Target, gate: Arc<Gate>) -> Self {
        Self {
            target,
            gate,
            state: Mutex::new(State {
                ticket: next_ticket(),
                phase: Phase::Waiting,
                started: None,
                amendment: None,
                revised: false,
            }),
        }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|bad| {
            let mut state = bad.into_inner();
            self.fail(&mut state);
            state
        })
    }

    fn fail(&self, state: &mut State) -> Issue {
        state.amendment = None;
        state.phase = Phase::Failed;
        self.gate.cancel();
        Issue::Stale
    }

    fn check(&self, state: &mut State) -> Result<(), Issue> {
        if state.phase == Phase::Failed || !self.gate.waiting() || state.started.is_some_and(|t| t.elapsed() >= LIMIT) {
            return Err(self.fail(state));
        }
        Ok(())
    }

    pub fn abort(&self) {
        self.fail(&mut self.state());
    }

    pub fn status(&self) -> (Phase, isize) {
        let s = self.state();
        (s.phase, s.ticket)
    }

    pub fn attempted(&self) -> bool {
        let s = self.state();
        s.started.is_some() || s.revised
    }

    pub fn revised(&self) -> bool {
        self.state().revised
    }

    pub fn live(&self) -> Result<(), Issue> {
        self.check(&mut self.state())
    }

    /// Called before the worker can display a review or execute any proposal.
    /// A simultaneous click and command must stop, never run both.
    pub fn boundary(&self, eligible: bool, proposal: bool) -> Result<(), Issue> {
        let mut s = self.state();
        self.check(&mut s)?;
        match s.phase {
            Phase::Waiting | Phase::Offered => {
                if proposal || (s.phase == Phase::Offered && !eligible) {
                    s.phase = Phase::Locked;
                } else if eligible {
                    s.phase = Phase::Offered;
                }
            }
            Phase::Locked => {}
            Phase::Stopping if eligible && !proposal => {}
            _ => return Err(self.fail(&mut s)),
        }
        Ok(())
    }

    pub fn request(&self, ticket: isize) -> Result<(), Issue> {
        let mut s = self.state();
        self.check(&mut s)?;
        if s.ticket != ticket || s.phase != Phase::Offered {
            return Err(self.fail(&mut s));
        }
        s.started = Some(Instant::now());
        s.phase = Phase::Stopping;
        Ok(())
    }

    pub fn stopped(&self) -> Result<(), Issue> {
        let mut s = self.state();
        self.check(&mut s)?;
        if s.phase != Phase::Stopping {
            return Err(self.fail(&mut s));
        }
        s.phase = Phase::Editing;
        Ok(())
    }

    pub fn review(&self, ticket: isize, delta: String) -> Result<(), Issue> {
        let safe = suitable(&delta);
        let mut s = self.state();
        self.check(&mut s)?;
        if s.phase != Phase::Editing || s.ticket != ticket || !safe {
            return Err(self.fail(&mut s));
        }
        s.phase = Phase::Confirming;
        s.amendment = Some(delta);
        Ok(())
    }

    pub fn approve(&self, ticket: isize, shown: &str) -> Result<(), Issue> {
        let mut s = self.state();
        self.check(&mut s)?;
        if s.phase != Phase::Confirming || s.ticket != ticket || s.amendment.as_deref() != Some(shown) {
            return Err(self.fail(&mut s));
        }
        s.phase = Phase::Approved;
        Ok(())
    }

    pub fn take_approved(&self) -> Result<Option<String>, Issue> {
        let mut s = self.state();
        self.check(&mut s)?;
        match s.phase {
            Phase::Approved => {
                s.phase = Phase::Submitting;
                s.amendment.take().map(Some).ok_or_else(|| self.fail(&mut s))
            }
            Phase::Editing | Phase::Confirming => Ok(None),
            _ => Err(self.fail(&mut s)),
        }
    }

    pub fn resumed(&self) -> Result<(), Issue> {
        let mut s = self.state();
        self.check(&mut s)?;
        if s.phase != Phase::Submitting {
            return Err(self.fail(&mut s));
        }
        // The new task may use the reviewed, one-write path. It cannot
        // recursively inherit another correction or the old approval.
        s.phase = Phase::Locked;
        s.revised = true;
        s.started = None;
        s.ticket = next_ticket();
        Ok(())
    }

    pub fn before_input(&self) -> Result<(), Issue> {
        let mut s = self.state();
        self.check(&mut s)?;
        if s.phase != Phase::Locked {
            return Err(self.fail(&mut s));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn offered() -> (Arc<Control>, isize) {
        let c = Arc::new(Control::new(
            Target {
                window: 1,
                pid: 12,
                created: 3,
                image: "Fixture".into(),
                title: "Sample".into(),
            },
            Arc::new(Gate::default()),
        ));
        c.boundary(true, false).unwrap();
        (c.clone(), c.status().1)
    }

    #[test]
    fn only_pre_action_not_routed_or_high_risk() {
        for text in ["换成蓝色", "use blue instead", &"字".repeat(1800)] {
            assert!(suitable(text));
        }
        for text in [
            "",
            "删除文件",
            "SendEmail",
            "Pay now",
            "切换到浏览器",
            "copy to clipboard",
            "打开记事本，然后输入「春游」",
            "接管点击 500 300",
            "用百度搜甲写到一个新的 Word，再搜乙也写进去",
            "a\u{202e}b",
            &"字".repeat(1801),
        ] {
            assert!(!suitable(text), "{text}");
        }
    }

    #[test]
    fn approval_is_single_use_bound_to_exact_text_and_generation() {
        let (c, id) = offered();
        c.request(id).unwrap();
        c.stopped().unwrap();
        assert_eq!(c.take_approved(), Ok(None));
        c.review(id, "blue".into()).unwrap();
        assert_eq!(c.take_approved(), Ok(None));
        c.approve(id, "blue").unwrap();
        assert_eq!(c.take_approved().unwrap().as_deref(), Some("blue"));
        c.resumed().unwrap();
        assert!(c.revised() && c.attempted());
        assert_eq!(c.status().0, Phase::Locked);
        c.boundary(true, false).unwrap();
        assert_eq!(c.status().0, Phase::Locked);
        assert_ne!(c.status().1, id);
        assert!(c.request(id).is_err());
        assert!(!c.gate.waiting());
    }

    #[test]
    fn a_request_for_guidance_cannot_resume_an_action_session() {
        for delta in ["教我怎么保存", "只给我步骤", "Draw a circle, do not operate."] {
            let (c, id) = offered();
            c.request(id).unwrap();
            c.stopped().unwrap();
            assert!(c.review(id, delta.into()).is_err());
            assert!(c.approve(id, delta).is_err());
            assert!(c.take_approved().is_err());
            assert!(c.before_input().is_err());
            assert!(!c.gate.waiting());
        }
        assert!(suitable("输入「教我怎么保存」"));
    }

    #[test]
    fn expired_or_changed_review_is_terminal() {
        for stale in [true, false] {
            let (c, id) = offered();
            c.request(id).unwrap();
            c.stopped().unwrap();
            c.review(id, "blue".into()).unwrap();
            if stale {
                c.state().started = Some(Instant::now() - Duration::from_secs(76));
            }
            assert!(c.approve(id, if stale { "blue" } else { "red" }).is_err());
            assert!(c.take_approved().is_err());
            assert!(!c.gate.waiting());
        }
    }

    #[test]
    fn reservation_and_worker_proposal_are_mutually_exclusive() {
        for _ in 0..64 {
            let (c, id) = offered();
            let other = c.clone();
            let worker = std::thread::spawn(move || other.boundary(false, true));
            let click = c.request(id);
            let proposal = worker.join().unwrap();
            assert!(click.is_err() || proposal.is_err());
            assert!(c.before_input().is_err() && !c.gate.waiting());
        }
    }

    #[test]
    fn approval_never_reopens_after_a_receipt() {
        let (c, id) = offered();
        c.boundary(false, true).unwrap();
        c.before_input().unwrap();
        c.gate.claim().unwrap();
        c.gate.received().unwrap();
        c.boundary(true, false).unwrap();
        assert_eq!(c.status().0, Phase::Locked);
        assert!(c.request(id).is_err());
    }
}
