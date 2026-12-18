//! Local window change detection to speed up visual transitions and avoid
//! wasting model calls on unchanged frames. Pure and OS-neutral.
use super::{Control, Issue};
use crate::frame::{self, Fingerprint};
use std::time::{Duration, Instant};

pub const SETTLE_BUDGET: Duration = Duration::from_millis(1200);
pub const SETTLE_TICK: Duration = Duration::from_millis(80);
pub const MAX_UNCHANGED_AFTER_ACTION: usize = 2;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VisualDelta {
    pub changed: bool,
    pub region: Option<[u16; 4]>,
    pub controls_changed: bool,
}

#[derive(Default)]
pub struct Tracker {
    last_fp: Option<Fingerprint>,
    last_jpeg: Option<Vec<u8>>,
    last_controls: Option<Vec<Control>>,
    action_since_capture: bool,
    unchanged_after_action: usize,
}

impl Tracker {
    pub fn last_fingerprint(&self) -> Option<&Fingerprint> {
        self.last_fp.as_ref()
    }

    pub fn mark_action(&mut self) {
        self.action_since_capture = true;
    }

    pub fn unchanged_streak(&self) -> usize {
        self.unchanged_after_action
    }

    /// Two consecutive actions with zero pixel change AND zero UIA control change
    /// indicates a stalled loop; stop instead of burning additional cloud vision calls.
    pub fn should_stop_unchanged(&self) -> bool {
        self.unchanged_after_action >= MAX_UNCHANGED_AFTER_ACTION
    }

    /// Reuse the previous turn's JPEG only when no action ran since capture,
    /// live pixels have not changed, and controls are unchanged (e.g., pure model-proposal retry).
    pub fn cached_jpeg_if_clean(&self, controls: &[Control], current_fp: &Fingerprint) -> Option<&[u8]> {
        if self.action_since_capture {
            return None;
        }
        let prev_fp = self.last_fp.as_ref()?;
        if frame::diff(prev_fp, current_fp).is_changed() {
            return None;
        }
        if self.last_controls.as_deref() == Some(controls) {
            self.last_jpeg.as_deref()
        } else {
            None
        }
    }

    pub fn observe(&mut self, controls: &[Control], fp: Fingerprint, jpeg: Vec<u8>) -> VisualDelta {
        let (changed, region) = match &self.last_fp {
            None => (true, None),
            Some(prev) => {
                let d = frame::diff(prev, &fp);
                (d.is_changed(), d.region)
            }
        };
        let controls_changed = self.last_controls.as_deref() != Some(controls);
        if self.action_since_capture {
            if !changed && !controls_changed {
                self.unchanged_after_action += 1;
            } else {
                self.unchanged_after_action = 0;
            }
        }
        self.last_fp = Some(fp);
        self.last_jpeg = Some(jpeg);
        self.last_controls = Some(controls.to_vec());
        self.action_since_capture = false;
        VisualDelta {
            changed,
            region,
            controls_changed,
        }
    }
}

/// Wait locally (zero network / zero JPEG encoding) until the window pixels
/// change from `baseline` and settle across two consecutive samples.
/// Returns `Ok(true)` if a settled visual change was observed, `Ok(false)` on budget timeout.
pub fn wait_for_settle(
    baseline: &Fingerprint,
    mut sample: impl FnMut() -> Result<Fingerprint, Issue>,
) -> Result<bool, Issue> {
    let start = Instant::now();
    wait_for_settle_with(
        baseline,
        SETTLE_BUDGET,
        SETTLE_TICK,
        &mut sample,
        || start.elapsed(),
        std::thread::sleep,
    )
}

fn wait_for_settle_with(
    baseline: &Fingerprint,
    budget: Duration,
    tick: Duration,
    sample: &mut impl FnMut() -> Result<Fingerprint, Issue>,
    mut elapsed: impl FnMut() -> Duration,
    mut sleep: impl FnMut(Duration),
) -> Result<bool, Issue> {
    let mut changed_sample: Option<Fingerprint> = None;
    loop {
        if elapsed() >= budget {
            return Ok(changed_sample.is_some());
        }
        let now = sample()?;
        if frame::diff(baseline, &now).is_changed() {
            if let Some(prev) = &changed_sample
                && !frame::diff(prev, &now).is_changed()
            {
                return Ok(true);
            }
            changed_sample = Some(now);
        } else {
            changed_sample = None;
        }
        let remaining = budget.saturating_sub(elapsed());
        if remaining.is_zero() {
            return Ok(changed_sample.is_some());
        }
        sleep(tick.min(remaining));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::desktop::Kind;
    use std::cell::Cell;

    fn ctrl(name: &str) -> Control {
        Control {
            kind: Kind::Button,
            name: name.into(),
            id: name.into(),
            bounds: [0, 0, 10, 10],
        }
    }

    #[test]
    fn tracker_reuses_jpeg_only_without_action_and_detects_visual_stall() {
        let mut t = Tracker::default();
        let controls = vec![ctrl("搜索")];
        let fp1 = [20u8; 256];
        let mut fp2 = fp1;
        fp2[0] = 200;
        fp2[1] = 200;

        let d1 = t.observe(&controls, fp1, vec![1, 2, 3]);
        assert!(d1.changed && d1.controls_changed);
        // Clean retry (no action, same controls, same pixels): cached JPEG is valid.
        assert_eq!(t.cached_jpeg_if_clean(&controls, &fp1), Some(&[1, 2, 3][..]));
        // Controls changed -> cache invalidated.
        assert!(t.cached_jpeg_if_clean(&[ctrl("查看结果")], &fp1).is_none());
        // Pixels changed even while UIA controls stayed identical -> cache invalidated.
        assert!(t.cached_jpeg_if_clean(&controls, &fp2).is_none());

        // Action occurred -> cache invalidated; unchanged pixels + controls increments stall counter.
        t.mark_action();
        assert!(t.cached_jpeg_if_clean(&controls, &fp1).is_none());
        let d2 = t.observe(&controls, fp1, vec![4, 5]);
        assert!(!d2.changed && !d2.controls_changed);
        assert_eq!(t.unchanged_streak(), 1);
        assert!(!t.should_stop_unchanged());

        // Second consecutive no-op action hits stall threshold.
        t.mark_action();
        let d3 = t.observe(&controls, fp1, vec![6, 7]);
        assert!(!d3.changed && !d3.controls_changed);
        assert!(t.should_stop_unchanged());

        // Visual change resets stall counter even when UIA controls stay identical.
        t.mark_action();
        let d4 = t.observe(&controls, fp2, vec![8, 9]);
        assert!(d4.changed && !d4.controls_changed);
        assert_eq!(t.unchanged_streak(), 0);
        assert!(!t.should_stop_unchanged());
    }

    #[test]
    fn settle_wait_exits_early_once_change_stabilizes_and_aborts_on_error() {
        let base = [10u8; 256];
        let mut mid = base;
        mid[0] = 120;
        mid[1] = 120;
        let mut final_fp = base;
        final_fp[0] = 220;
        final_fp[1] = 220;
        let mut seq = [base, mid, final_fp, final_fp].into_iter();
        let time = Cell::new(Duration::ZERO);
        let changed = wait_for_settle_with(
            &base,
            SETTLE_BUDGET,
            SETTLE_TICK,
            &mut || Ok(seq.next().unwrap()),
            || time.get(),
            |d| time.set(time.get() + d),
        )
        .unwrap();
        assert!(changed);
        assert_eq!(seq.len(), 0);
        assert!(time.get() < SETTLE_BUDGET);

        // Unchanged screen returns Ok(false) on budget timeout.
        let time2 = Cell::new(Duration::ZERO);
        let unchanged = wait_for_settle_with(
            &base,
            Duration::from_millis(240),
            SETTLE_TICK,
            &mut || Ok(base),
            || time2.get(),
            |d| time2.set(time2.get() + d),
        )
        .unwrap();
        assert!(!unchanged);

        // Cancellation / stale target aborts immediately.
        let err = wait_for_settle_with(
            &base,
            SETTLE_BUDGET,
            SETTLE_TICK,
            &mut || Err(Issue::Stale),
            || Duration::ZERO,
            |_| panic!("must not sleep on error"),
        );
        assert_eq!(err, Err(Issue::Stale));
    }
}
