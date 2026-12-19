//! Bounded failure recovery for multi-step desktop planning.
//! Never retries an action after the execution gate has been claimed or cancelled.
use super::{Gate, Issue, clean};

pub const MAX_RECOVERIES: usize = 5;
pub const MAX_INVALID: usize = 2;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stage {
    BeforeCommit,
    AfterClick,
    ModelProposal,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Decision {
    Replan(String),
    Stop(Issue),
}

#[derive(Debug, Default, Clone)]
pub struct Tracker {
    count: usize,
    invalid_streak: usize,
    last_reason: Option<String>,
}

impl Tracker {
    pub fn count(&self) -> usize {
        self.count
    }

    pub fn remaining(&self) -> usize {
        MAX_RECOVERIES.saturating_sub(self.count)
    }

    pub fn last_reason(&self) -> Option<&str> {
        self.last_reason.as_deref()
    }

    pub fn reset_streak(&mut self) {
        self.invalid_streak = 0;
    }

    pub fn handle(&mut self, gate: &Gate, stage: Stage, issue: Issue, detail: &str) -> Decision {
        // Hard safety rule: never recover if a step was already submitted or cancelled.
        if !gate.waiting() {
            return Decision::Stop(if gate.submitted() {
                Issue::Unconfirmed
            } else {
                Issue::Stale
            });
        }
        if self.count >= MAX_RECOVERIES {
            return Decision::Stop(issue);
        }
        let base = match (stage, issue) {
            (Stage::BeforeCommit, Issue::Missing) => {
                self.invalid_streak = 0;
                "pre-commit skipped: control missing; inspect fresh observation and choose another step or ask"
            }
            (Stage::BeforeCommit, Issue::Ambiguous) => {
                self.invalid_streak = 0;
                "pre-commit skipped: multiple matching controls; pick a unique control or ask the user"
            }
            (Stage::BeforeCommit, Issue::Unavailable) => {
                self.invalid_streak = 0;
                "pre-commit skipped: control unavailable, read-only or non-empty; choose another control, visual gesture if allowed, or ask"
            }
            (Stage::BeforeCommit, Issue::Stale) => {
                self.invalid_streak = 0;
                "pre-commit skipped: control changed before commit; inspect fresh observation"
            }
            (Stage::AfterClick, Issue::NoTransition) => {
                self.invalid_streak = 0;
                "observation note: no new UIA control appeared after previous click; inspect fresh state, never repeat the click, finish or ask if uncertain"
            }
            (Stage::ModelProposal, Issue::InvalidPlan) => {
                self.invalid_streak += 1;
                if self.invalid_streak > MAX_INVALID {
                    return Decision::Stop(issue);
                }
                "proposal rejected: invalid schema or out-of-scope op; choose one valid op from current capabilities or answer/finish"
            }
            (Stage::ModelProposal, Issue::Repeated) => {
                self.invalid_streak += 1;
                if self.invalid_streak > MAX_INVALID {
                    return Decision::Stop(issue);
                }
                "proposal rejected: action already committed; never repeat committed actions, choose next step or finish"
            }
            _ => return Decision::Stop(issue),
        };
        let suffix: String = detail
            .chars()
            .filter(|c| !c.is_control() && clean(&c.to_string()))
            .take(80)
            .collect();
        let note = if suffix.trim().is_empty() {
            base.to_owned()
        } else {
            format!("{base} ({})", suffix.trim())
        };
        self.count += 1;
        self.last_reason = Some(note.clone());
        Decision::Replan(note)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn never_recovers_after_submitted_or_cancelled_gate() {
        let mut t = Tracker::default();
        let gate = Gate::default();
        gate.claim().unwrap();
        assert_eq!(
            t.handle(&gate, Stage::BeforeCommit, Issue::Stale, "btn"),
            Decision::Stop(Issue::Unconfirmed)
        );
        assert_eq!(t.count(), 0);

        let gate = Gate::default();
        gate.cancel();
        assert_eq!(
            t.handle(&gate, Stage::BeforeCommit, Issue::Missing, "btn"),
            Decision::Stop(Issue::Stale)
        );
        assert_eq!(t.count(), 0);
    }

    #[test]
    fn unconfirmed_and_terminal_issues_always_stop() {
        let mut t = Tracker::default();
        let gate = Gate::default();
        for issue in [
            Issue::Unconfirmed,
            Issue::Timeout,
            Issue::Limit,
            Issue::Model,
            Issue::NoBrain,
            Issue::VisionUnavailable,
            Issue::NoFrame,
            Issue::ModifierHeld,
        ] {
            assert_eq!(t.handle(&gate, Stage::BeforeCommit, issue, ""), Decision::Stop(issue));
        }
        assert_eq!(t.count(), 0);
    }

    #[test]
    fn pre_commit_and_no_transition_replan_within_budget() {
        let mut t = Tracker::default();
        let gate = Gate::default();
        let Decision::Replan(first) = t.handle(&gate, Stage::BeforeCommit, Issue::Unavailable, "关键词") else {
            panic!("expected replan");
        };
        assert!(first.contains("unavailable"));
        assert!(first.contains("关键词"));
        assert_eq!(t.count(), 1);
        assert_eq!(t.remaining(), MAX_RECOVERIES - 1);

        let Decision::Replan(second) = t.handle(&gate, Stage::AfterClick, Issue::NoTransition, "") else {
            panic!("expected second replan");
        };
        assert!(second.contains("never repeat the click"));
        assert_eq!(t.count(), 2);
        assert_eq!(t.remaining(), MAX_RECOVERIES - 2);
        for n in 3..=MAX_RECOVERIES {
            assert!(matches!(
                t.handle(&gate, Stage::BeforeCommit, Issue::Unavailable, ""),
                Decision::Replan(_)
            ));
            assert_eq!(t.count(), n);
        }
        assert_eq!(t.remaining(), 0);

        // Budget exhausted: the next failure stops.
        assert_eq!(
            t.handle(&gate, Stage::BeforeCommit, Issue::Missing, ""),
            Decision::Stop(Issue::Missing)
        );
    }

    #[test]
    fn invalid_proposal_streak_is_bounded() {
        let mut t = Tracker::default();
        let gate = Gate::default();
        assert!(matches!(
            t.handle(&gate, Stage::ModelProposal, Issue::InvalidPlan, ""),
            Decision::Replan(_)
        ));
        assert!(matches!(
            t.handle(&gate, Stage::ModelProposal, Issue::Repeated, ""),
            Decision::Replan(_)
        ));
        assert_eq!(
            t.handle(&gate, Stage::ModelProposal, Issue::InvalidPlan, ""),
            Decision::Stop(Issue::InvalidPlan)
        );
    }
}
