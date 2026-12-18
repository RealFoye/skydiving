//! Read-only waits on the existing UIA worker. Never retry a mutation or a model request.
use super::{Action, Control, Gate, Issue};
use std::time::{Duration, Instant};

const TICK: Duration = Duration::from_millis(100);
const READBACK: Duration = Duration::from_millis(1500);
const REFRESH: Duration = Duration::from_millis(2500);

fn poll<T>(
    budget: Duration,
    timeout: Issue,
    mut sample: impl FnMut() -> Result<Option<T>, Issue>,
    mut elapsed: impl FnMut() -> Duration,
    mut sleep: impl FnMut(Duration),
) -> Result<T, Issue> {
    loop {
        if elapsed() >= budget {
            return Err(timeout);
        }
        let result = sample()?;
        let remaining = budget.saturating_sub(elapsed());
        if remaining.is_zero() {
            return Err(timeout);
        }
        if let Some(value) = result {
            return Ok(value);
        }
        sleep(TICK.min(remaining));
    }
}

/// Only an unchanged old value can mean "pending". A conflicting value,
/// invalid identity or cancelled gate means the outcome is uncertain.
pub fn verify(gate: &Gate, mut read: impl FnMut() -> Result<bool, Issue>) -> Result<(), Issue> {
    let start = Instant::now();
    poll(
        READBACK,
        Issue::Unconfirmed,
        || {
            if !gate.submitted() {
                return Err(Issue::Unconfirmed);
            }
            let matches = read().map_err(|_| Issue::Unconfirmed)?;
            if !gate.submitted() {
                return Err(Issue::Unconfirmed);
            }
            Ok(matches.then_some(()))
        },
        || start.elapsed(),
        std::thread::sleep,
    )
}

pub fn field_matches(actual: &str, expected: &str) -> Result<bool, Issue> {
    if actual == expected {
        Ok(true)
    } else if actual.is_empty() {
        Ok(false)
    } else {
        Err(Issue::Unconfirmed)
    }
}

pub enum After {
    Verified,
    Invoked(Vec<Control>),
}

impl After {
    /// Geometry, reordering and disappearing buttons don't prove a new page
    /// is ready. Require a new candidate, then a second identical observation.
    fn ready(&self, list: &[Control], next: Option<&Action>) -> Result<bool, Issue> {
        let target = if let Some(action) = next {
            match action.resolve(list) {
                Ok(index) => Some(index),
                Err(Issue::Missing) => return Ok(false),
                Err(e) => return Err(e),
            }
        } else {
            None
        };
        match self {
            Self::Verified => Ok(!list.is_empty()),
            Self::Invoked(old) => {
                let new = |c: &Control| {
                    !old.iter()
                        .any(|prior| prior.kind == c.kind && prior.name == c.name && prior.id == c.id)
                };
                Ok(match target {
                    Some(i) => new(&list[i]),
                    None => list.iter().any(new),
                })
            }
        }
    }

    pub fn observe(
        &self,
        next: Option<&Action>,
        mut scan: impl FnMut() -> Result<Vec<Control>, Issue>,
    ) -> Result<Vec<Control>, Issue> {
        let start = Instant::now();
        let mut previous = None;
        let timeout = match self {
            Self::Verified => Issue::Timeout,
            Self::Invoked(_) => Issue::NoTransition,
        };
        poll(
            REFRESH,
            timeout,
            || {
                let list = scan()?;
                if !self.ready(&list, next)? {
                    previous = None;
                } else if previous.as_ref() == Some(&list) {
                    return Ok(Some(list));
                } else {
                    previous = Some(list);
                }
                Ok(None)
            },
            || start.elapsed(),
            std::thread::sleep,
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::desktop::Kind;
    use std::cell::Cell;

    fn button(name: &str) -> Control {
        Control {
            kind: Kind::Button,
            name: name.into(),
            id: name.into(),
            bounds: [1, 2, 50, 30],
        }
    }

    #[test]
    fn practice_chain_never_reinvokes_search_while_the_next_button_is_disabled() {
        use crate::agent::local_steps;
        let steps = local_steps("输入「春游」，然后点击搜索按钮，再点击查看结果按钮").unwrap();
        assert_eq!(steps.len(), 3);
        let gate = Gate::default();
        let mut submitted = Vec::new();
        let mut page = vec![
            Control {
                kind: Kind::Field,
                ..button("关键词")
            },
            button("搜索"),
        ];
        for (i, action) in steps.iter().enumerate() {
            if i == 2 {
                let mut scans = 0;
                page = After::Invoked(page.clone())
                    .observe(Some(action), || {
                        assert!(gate.waiting());
                        scans += 1;
                        let mut now = page.clone();
                        if scans >= 4 {
                            now.push(button("查看结果"));
                        }
                        Ok(now)
                    })
                    .unwrap();
                assert_eq!(scans, 5);
            }
            let index = action.resolve(&page).unwrap();
            gate.claim().unwrap();
            submitted.push(page[index].name.clone());
            gate.received().unwrap();
        }
        assert_eq!(submitted, ["关键词", "搜索", "查看结果"]);
    }

    #[test]
    fn delayed_fill_only_reads_the_same_field_and_keeps_the_gate_closed() {
        let gate = Gate::default();
        gate.claim().unwrap();
        let mut values = ["", "", "周五"].into_iter();
        verify(&gate, || {
            assert_eq!(gate.claim(), Err(Issue::Stale));
            field_matches(values.next().unwrap(), "周五")
        })
        .unwrap();
        assert_eq!(values.len(), 0);
        assert!(gate.submitted());
        gate.received().unwrap();
        assert!(gate.waiting());
    }

    #[test]
    fn conflicting_text_or_lost_identity_does_not_wait_for_a_later_match() {
        let gate = Gate::default();
        gate.claim().unwrap();
        let mut reads = 0;
        assert_eq!(
            verify(&gate, || {
                reads += 1;
                field_matches("有人正在输入", "周五")
            }),
            Err(Issue::Unconfirmed)
        );
        assert_eq!(reads, 1);
        assert_eq!(verify(&gate, || Err(Issue::Stale)), Err(Issue::Unconfirmed));
        assert!(!gate.waiting());
    }

    #[test]
    fn cancelled_during_readback_cannot_report_success_or_start_another_step() {
        let gate = Gate::default();
        gate.claim().unwrap();
        let result = verify(&gate, || {
            assert!(gate.cancel());
            Ok(true)
        });
        assert_eq!(result, Err(Issue::Unconfirmed));
        assert_eq!(verify(&gate, || panic!("late read")), Err(Issue::Unconfirmed));
        assert_eq!(gate.received(), Err(Issue::Unconfirmed));
        assert_eq!(gate.claim(), Err(Issue::Stale));
    }

    #[test]
    fn a_late_read_after_the_budget_is_never_accepted() {
        let time = Cell::new(Duration::ZERO);
        let result = poll(
            READBACK,
            Issue::Unconfirmed,
            || {
                time.set(READBACK);
                Ok(Some(()))
            },
            || time.get(),
            |_| panic!("slept after deadline"),
        );
        assert_eq!(result, Err(Issue::Unconfirmed));
    }

    #[test]
    fn unchanged_page_times_out_without_retrying_the_action() {
        let time = Cell::new(Duration::ZERO);
        let after = After::Invoked(vec![button("搜索")]);
        let result = poll(
            REFRESH,
            Issue::NoTransition,
            || Ok(after.ready(&[button("搜索")], None)?.then_some(())),
            || time.get(),
            |d| time.set(time.get() + d),
        );
        assert_eq!(result, Err(Issue::NoTransition));
        assert_eq!(time.get(), REFRESH);
    }

    #[test]
    fn reorder_layout_shift_and_disappearance_are_not_new_controls() {
        let after = After::Invoked(vec![button("搜索"), button("重置")]);
        let mut old = button("搜索");
        old.bounds[0] += 1;
        assert!(!after.ready(&[button("重置"), old], None).unwrap());
        assert!(!after.ready(&[button("重置")], None).unwrap());
        assert!(!after.ready(&[], None).unwrap());
        assert!(after.ready(&[button("查看结果")], None).unwrap());
        assert!(
            !after
                .ready(&[button("重置"), button("加载中")], Some(&Action::Click("重置".into())))
                .unwrap()
        );
    }

    #[test]
    fn exact_local_target_must_appear_and_stay_stable_across_two_scans() {
        let after = After::Invoked(vec![button("搜索")]);
        let next = Action::Click("查看结果".into());
        let ready = vec![button("查看结果")];
        let mut scans = [
            vec![button("搜索")],
            ready.clone(),
            vec![],
            ready.clone(),
            ready.clone(),
        ]
        .into_iter();
        assert_eq!(after.observe(Some(&next), || Ok(scans.next().unwrap())), Ok(ready));
        assert_eq!(scans.len(), 0);
    }

    #[test]
    fn ambiguous_or_stale_target_aborts_immediately() {
        let action = Action::Click("查看结果".into());
        let duplicate = vec![button("查看结果"), button("查看结果")];
        assert_eq!(
            After::Verified.observe(Some(&action), || Ok(duplicate.clone())),
            Err(Issue::Ambiguous)
        );
        let mut scans = [Ok(vec![button("查看结果")]), Err(Issue::Stale)].into_iter();
        assert_eq!(
            After::Verified.observe(Some(&action), || scans.next().unwrap()),
            Err(Issue::Stale)
        );
    }
}
