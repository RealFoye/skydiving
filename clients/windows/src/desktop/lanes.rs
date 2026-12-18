//! Independent, explicitly assigned UIA tasks. There is one authorization
//! bit per lane and one shared cancellation point, even if a worker is
//! blocked inside a provider, UI Automation or a confirmation.
use super::{Gate, Issue, Target, clean, content, gesture::Gesture, route};
use std::sync::{
    Arc,
    atomic::{AtomicU16, Ordering::SeqCst},
};

pub const MAX: usize = 3;
pub const GOAL_LIMIT: usize = 512;

/// Plain labels and one independent instruction. No plan output is ever
/// passed back into the splitter or used to choose another window.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Assignment {
    pub target: Target,
    pub goal: String,
}

pub fn independent(goal: &str) -> bool {
    independent_with_limit(goal, GOAL_LIMIT)
}

pub(super) fn independent_with_limit(goal: &str, limit: usize) -> bool {
    let s = goal.trim().to_ascii_lowercase();
    (1..=limit).contains(&s.chars().count())
        && clean(goal)
        && !content::has_slot(&s)
        && route::parse(&s).is_none()
        && Gesture::parse(&s).is_none()
        && super::gesture::requested(&s).is_none()
        && ![
            "剪贴板",
            "剪貼簿",
            "跨窗口",
            "切换到",
            "切換到",
            "另一路",
            "上一步",
            "其他窗口",
            "复制到",
            "复制自",
            "转填",
            "填到",
            "传给",
            "粘贴",
            "黏贴",
            "根据上",
            "用上面",
            "上述结果",
            "把结果",
            "获取结果",
            "剪切到",
            "转到前台",
            "切到前台",
            "其他应用",
            "另一个窗口",
            "刚才的结果",
            "clipboard",
            "previous step",
            "other window",
            "other app",
            "other task",
            "other lane",
            "previous result",
            "its result",
            "those results",
            "that result",
            "copy from",
            "copy to",
            "paste ",
            "transfer to",
            "switch to ",
            "to the foreground",
        ]
        .iter()
        .any(|p| s.contains(p))
}

/// Even a confirmed lane must not issue a clipboard or app switch
/// through a named button. Also check camelCase UIA automation IDs.
pub fn control_allowed(label: &str, id: &str) -> bool {
    [label, id].iter().all(|field| {
        if !clean(field) {
            return false;
        }
        let mut text = String::new();
        let mut lower = false;
        for ch in field.chars() {
            if !ch.is_alphanumeric() || (lower && ch.is_uppercase()) {
                text.push(' ');
            }
            lower = ch.is_lowercase();
            if ch.is_alphanumeric() {
                text.extend(ch.to_lowercase());
            }
        }
        ![
            "剪贴板",
            "剪貼簿",
            "复制",
            "複製",
            "粘贴",
            "黏贴",
            "貼上",
            "粘貼",
            "剪切",
            "剪下",
            "打开应用",
            "開啟應用",
            "切换应用",
            "切換應用",
            "切换窗口",
            "切換視窗",
            "open app",
            "open in",
            "switch to",
            "switch window",
        ]
        .iter()
        .any(|p| text.contains(p))
            && !text
                .split_whitespace()
                .any(|w| matches!(w, "clipboard" | "copy" | "cut" | "paste" | "launch"))
    })
}

pub fn validate(tasks: &[Assignment]) -> Result<(), Issue> {
    if !(2..=MAX).contains(&tasks.len()) {
        return Err(Issue::Missing);
    }
    for (i, task) in tasks.iter().enumerate() {
        let t = &task.target;
        if t.window == 0
            || t.pid == 0
            || t.created == 0
            || !clean(&t.title)
            || !clean(&t.image)
            || t.title.trim().is_empty()
            || t.image.trim().is_empty()
        {
            return Err(Issue::Stale);
        }
        if tasks[..i].iter().any(|other| other.target.window == t.window) {
            return Err(Issue::Ambiguous);
        }
        if !independent(&task.goal) {
            return Err(Issue::InvalidPlan);
        }
    }
    Ok(())
}

/// Split only explicit parallel clauses, outside quoted text. The caller
/// still requires a separate review of each target and each editable goal.
pub fn prefill(line: &str, windows: &[Target]) -> Option<Vec<(Option<usize>, String)>> {
    if !clean(line) || line.chars().count() > 1800 {
        return None;
    }
    let mut rest = line.trim().strip_prefix("一边").unwrap_or(line.trim());
    let mut out = Vec::new();
    loop {
        let mut quote = None;
        let mut cut = None;
        for (i, ch) in rest.char_indices() {
            if let Some(end) = quote {
                if end == ch {
                    quote = None;
                }
                continue;
            }
            quote = match ch {
                '「' => Some('」'),
                '“' => Some('”'),
                '"' => Some('"'),
                '」' | '”' => return None,
                _ => None,
            };
            let tail = &rest[i..];
            if let Some((sep, _)) = [
                ("，一边", "在"),
                ("，同时", "在"),
                ("；", "在"),
                (", while ", "in "),
                ("; ", "in "),
            ]
            .into_iter()
            .find(|(s, next)| tail.strip_prefix(s).is_some_and(|v| v.starts_with(next)))
            {
                cut = Some((i, sep.len()));
                break;
            }
        }
        if quote.is_some() || out.len() == MAX {
            return None;
        }
        let clause = rest[..cut.map_or(rest.len(), |v| v.0)].trim();
        let clause = clause
            .strip_prefix('在')
            .or_else(|| clause.strip_prefix("in "))?
            .trim_start();
        let (name, goal) = if let Some((open, close)) = [('「', '」'), ('“', '”'), ('"', '"')]
            .into_iter()
            .find(|(l, _)| clause.starts_with(*l))
        {
            clause.strip_prefix(open)?.split_once(close)?
        } else if let Some(n) = clause
            .char_indices()
            .map(|(i, _)| i)
            .filter(|i| *i > 0)
            .take(32)
            .filter(|&i| route::known_images(&clause[..i]).is_some() && !clause[..i].ends_with(' '))
            .filter(|&i| {
                !clause[..i].ends_with(|c: char| c.is_ascii_alphanumeric())
                    || !clause[i..].starts_with(|c: char| c.is_ascii_alphanumeric())
            })
            .last()
        {
            clause.split_at(n)
        } else {
            clause.split_once(char::is_whitespace)?
        };
        let goal = goal.trim().strip_prefix('里').unwrap_or(goal.trim()).trim();
        if name.trim().is_empty() || name.chars().count() > 240 || !independent(goal) {
            return None;
        }
        let index = route::resolve(windows, name.trim()).ok();
        out.push((index, goal.to_owned()));
        let Some((at, len)) = cut else { break };
        rest = &rest[at + len..];
    }
    (out.len() >= 2).then_some(out)
}

const ABORT: u16 = 1 << 15;
const STOP: u16 = 1;
const PAUSE: u16 = 2;
const APPROVED: u16 = 4;

struct Batch {
    id: String,
    flags: AtomicU16,
    gates: [Arc<Gate>; MAX],
}

#[derive(Clone)]
pub struct LaneHandle {
    batch: Arc<Batch>,
    slot: usize,
}

impl LaneHandle {
    pub fn group_of(id: String, n: usize) -> Result<Vec<Self>, Issue> {
        if !(2..=MAX).contains(&n) || id.is_empty() {
            return Err(Issue::InvalidPlan);
        }
        let batch = Arc::new(Batch {
            id,
            flags: AtomicU16::new(0),
            gates: Default::default(),
        });
        Ok((0..n)
            .map(|slot| Self {
                batch: batch.clone(),
                slot,
            })
            .collect())
    }

    pub fn group(&self) -> &str {
        &self.batch.id
    }
    pub fn id(&self) -> u8 {
        self.slot as u8 + 1
    }
    pub fn gate(&self) -> &Arc<Gate> {
        &self.batch.gates[self.slot]
    }
    fn bits(&self, what: u16) -> u16 {
        what << (self.slot * 3)
    }

    pub fn stopped(&self) -> bool {
        self.batch.flags.load(SeqCst) & (ABORT | self.bits(STOP)) != 0
    }
    pub fn paused(&self) -> bool {
        self.batch.flags.load(SeqCst) & self.bits(PAUSE) != 0
    }

    // compare_exchange works across the supported Rust toolchains.
    fn update(&self, next: impl Fn(u16) -> Option<u16>) -> Result<(), Issue> {
        let mut current = self.batch.flags.load(SeqCst);
        loop {
            let desired = next(current).ok_or(Issue::Stale)?;
            match self.batch.flags.compare_exchange_weak(current, desired, SeqCst, SeqCst) {
                Ok(_) => return Ok(()),
                Err(now) => current = now,
            }
        }
    }

    /// Pause invalidates any approval that has not reached a commit. A
    /// resume never restores it and cannot unset STOP or the shared ABORT.
    pub fn set_paused(&self, paused: bool) {
        if paused {
            let _ = self.update(|f| Some((f | self.bits(PAUSE)) & !self.bits(APPROVED)));
        } else {
            self.batch.flags.fetch_and(!self.bits(PAUSE), SeqCst);
        }
    }

    fn change_approval(&self, grant: bool) -> Result<(), Issue> {
        self.update(|flags| {
            let live = flags & (ABORT | self.bits(STOP | PAUSE)) == 0;
            let approved = flags & self.bits(APPROVED) != 0;
            (live && grant != approved).then_some(flags ^ self.bits(APPROVED))
        })
    }

    /// The GUI arms one reviewed command. It does not claim a UIA call.
    pub fn approve(&self) -> Result<(), Issue> {
        if !self.gate().waiting() {
            return Err(Issue::Stale);
        }
        self.change_approval(true)
    }

    /// The last CAS competes with stop-all on *the same atomic word*.
    /// A call already committed cannot be rolled back or replayed.
    pub fn claim(&self) -> Result<(), Issue> {
        let mask = ABORT | self.bits(STOP | PAUSE | APPROVED);
        if self.batch.flags.load(SeqCst) & mask != self.bits(APPROVED) {
            return Err(Issue::Stale);
        }
        self.gate().claim()?;
        if self.change_approval(false).is_err() {
            self.stop();
            return Err(Issue::Stale);
        }
        Ok(())
    }

    pub fn stop(&self) -> bool {
        self.batch.flags.fetch_or(self.bits(STOP), SeqCst);
        self.gate().cancel()
    }

    pub fn stop_all(&self) -> bool {
        self.batch.flags.fetch_or(ABORT, SeqCst);
        let mut submitted = false;
        for gate in &self.batch.gates {
            submitted |= gate.cancel();
        }
        submitted
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};

    fn target(n: isize, title: &str, image: &str) -> Target {
        Target {
            window: n,
            pid: 10,
            created: 41,
            title: title.into(),
            image: image.into(),
        }
    }
    fn group() -> Vec<LaneHandle> {
        LaneHandle::group_of("one".into(), 3).unwrap()
    }

    #[test]
    fn prefill_only_explicit_parallel_clauses_not_quoted_content_or_ambiguous_windows() {
        let windows = [
            target(1, "Notes A", "notepad.exe"),
            target(2, "List", "excel.exe"),
            target(3, "Notes B", "notepad.exe"),
            target(4, "Prices", "msedge.exe"),
        ];
        assert_eq!(
            prefill(
                "一边在浏览器查竞品价格，一边在 Excel 整理数据，同时在记事本里起草摘要",
                &windows
            ),
            Some(vec![
                (Some(3), "查竞品价格".into()),
                (Some(1), "整理数据".into()),
                (None, "起草摘要".into())
            ])
        );
        assert_eq!(
            prefill(r#"in "Notes B" type "x, while in y", while in Excel search"#, &windows),
            Some(vec![
                (Some(2), r#"type "x, while in y""#.into()),
                (Some(1), "search".into())
            ])
        );
        for bad in [
            "在记事本里填写",
            "在「A」输入「同时在 B 查找」，然后在 C 继续",
            "在 A 操作，同时在 B 粘贴{结果}",
            "在 A 输入「内容，同时在 B 操作",
            "在 A 点击，同时在 B 复制到另一路",
            "in A click, while in B scroll 5 6 7",
            "in A go; in B go; in C go; in D go",
        ] {
            assert_eq!(prefill(bad, &windows), None, "{bad}");
        }
    }

    #[test]
    fn clipboard_and_launch_controls_never_qualify_for_parallel_execution() {
        for (name, id) in [
            ("复制到剪贴板", "b"),
            ("Next", "cutButton"),
            ("Open in app", "Open"),
            ("貼上", ""),
            ("Go", "app_launch"),
            ("Open", "PasteText"),
        ] {
            assert!(!control_allowed(name, id));
        }
        assert!(control_allowed("Search", "searchSubmit"));
        assert!(control_allowed("Copyright", "copyrightTab"));
    }

    #[test]
    fn one_task_per_window_even_if_titles_or_processes_match() {
        let a = Assignment {
            target: target(1, "Notes", "notes.exe"),
            goal: "Filter".into(),
        };
        let mut b = a.clone();
        assert_eq!(validate(&[a.clone(), b.clone()]), Err(Issue::Ambiguous));
        b.target.window = 2;
        assert_eq!(validate(&[a.clone(), b.clone()]), Ok(()));
        assert_eq!(validate(std::slice::from_ref(&a)), Err(Issue::Missing));
        for rejected in [
            "type {result}",
            "clipboard",
            "把结果写到另一个窗口",
            "paste the previous result",
            "打开记事本，然后搜索",
            "输入\u{202e}文字",
            "click\nok",
            " ",
        ] {
            b.goal = rejected.into();
            assert_eq!(validate(&[a.clone(), b.clone()]), Err(Issue::InvalidPlan));
        }
    }

    #[test]
    fn review_permits_are_single_use_local_and_pause_revokes_a_pending_commit() {
        let batch = group();
        let [a, b, c] = &batch[..] else { unreachable!() };
        assert_eq!(a.group(), b.group());
        assert_ne!(a.id(), c.id());
        a.approve().unwrap();
        assert!(a.approve().is_err());
        a.set_paused(true);
        assert!(a.paused() && a.approve().is_err());
        assert!(!b.paused());
        b.approve().unwrap();
        b.claim().unwrap();
        b.gate().received().unwrap();
        assert!(b.claim().is_err());
        a.set_paused(false);
        assert!(a.claim().is_err());
        assert!(!c.stopped());
        c.approve().unwrap();
        c.claim().unwrap();
        assert!(c.stop());
        assert!(c.gate().received().is_err());
        c.set_paused(false);
        assert!(c.approve().is_err());
    }

    #[test]
    fn blocked_workers_cannot_replay_an_approved_step_after_single_or_global_stop() {
        use std::sync::Barrier;
        use std::thread;
        for global in [false, true] {
            let batch = group();
            let ready = Barrier::new(MAX + 1);
            let resume = Barrier::new(MAX + 1);
            thread::scope(|scope| {
                for lane in &batch {
                    scope.spawn(|| {
                        lane.approve().unwrap();
                        ready.wait();
                        resume.wait();
                        let permitted = lane.claim().is_ok();
                        assert_eq!(permitted, !global && lane.id() != 2);
                        if permitted {
                            lane.gate().received().unwrap();
                        }
                        assert!(lane.claim().is_err());
                    });
                }
                ready.wait();
                if global {
                    batch[0].stop_all();
                } else {
                    batch[1].stop();
                }
                resume.wait();
            });
        }
    }

    #[test]
    fn all_lanes_are_cut_off_without_waiting_for_a_stalled_worker() {
        let batch = group();
        let separate = group();
        batch[0].approve().unwrap();
        batch[1].set_paused(true);
        batch[2].approve().unwrap();
        batch[2].claim().unwrap();
        let now = Instant::now();
        assert!(batch[0].stop_all());
        let elapsed = now.elapsed();
        for lane in &batch {
            assert!(lane.stopped());
            lane.set_paused(false);
            assert!(!lane.gate().waiting());
            assert!(lane.approve().is_err() && lane.claim().is_err());
        }
        assert!(batch[2].gate().received().is_err());
        assert!(separate.iter().all(|lane| !lane.stopped()));
        eprintln!("atomic stop-all for {} lanes: {elapsed:?}", batch.len());
        assert!(elapsed < Duration::from_millis(50));
    }
}
