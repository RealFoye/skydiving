//! Local one-window command vocabulary. No model, coordinates, fuzzy
//! matching, implicit send, or search for a substitute target.
pub mod content;
pub mod gesture;
pub mod guide;
pub mod guide_request;
pub mod lanes;
#[cfg(any(windows, test))]
pub(crate) mod launch;
pub mod ocr;
pub mod policy;
pub mod readiness;
pub mod recovery;
pub mod reply;
pub mod route;
pub mod session;
#[cfg(any(windows, test))]
pub mod steer;
pub mod tiling;
pub mod vision;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Target {
    pub window: isize,
    pub pid: u32,
    pub created: u64,
    pub title: String,
    pub image: String,
}
impl Target {
    pub fn allowed(&self, current: Option<&Self>, foreground: isize, owner: isize) -> bool {
        foreground == owner && current == Some(self)
    }
    pub fn allowed_for_takeover(&self, current: Option<&Self>, foreground: isize, owner: isize) -> bool {
        current == Some(self) && (foreground == owner || foreground == self.window)
    }
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Button,
    Field,
    Checkbox,
    Tab,
}
impl Kind {
    pub fn wire(self) -> &'static str {
        match self {
            Self::Field => "field",
            Self::Button => "button",
            Self::Checkbox => "checkbox",
            Self::Tab => "tab",
        }
    }
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Control {
    pub kind: Kind,
    pub name: String,
    pub id: String,
    pub bounds: [i32; 4],
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Action {
    Maximize,
    Minimize,
    Restore,
    Click(String),
    Check { label: String, checked: bool },
    SelectTab(String),
    Fill { field: String, value: String },
    Gesture(gesture::Gesture),
}

pub fn clean(s: &str) -> bool {
    !s.chars().any(|c| {
        c.is_control() || matches!(c,'\u{2028}'..='\u{202e}'|'\u{2066}'..='\u{2069}'|'\u{200b}'..='\u{200f}'|'\u{feff}')
    })
}
fn unquote(s: &str) -> Option<&str> {
    let s = s.trim();
    if s.is_empty() {
        return None;
    }
    for (start, end) in [('「', '」'), ('“', '”'), ('"', '"')] {
        if let Some(rest) = s.strip_prefix(start) {
            let inside = rest.strip_suffix(end)?;
            return (!inside.trim().is_empty() && !inside.contains([start, end])).then_some(inside);
        }
    }
    (!s.contains(['「', '」', '“', '”', '"'])).then_some(s)
}
impl Action {
    pub fn parse(line: &str) -> Option<Self> {
        if !clean(line) || line.chars().count() > 512 {
            return None;
        }
        let line = line.trim().trim_end_matches(['。', '！']).trim();
        let line = line.strip_prefix("请").unwrap_or(line).trim();
        match line {
            "最大化" | "最大化窗口" | "最大化当前窗口" | "maximize" => Some(Self::Maximize),
            "最小化" | "最小化窗口" | "最小化当前窗口" | "minimize" => Some(Self::Minimize),
            "还原" | "还原窗口" | "还原当前窗口" | "restore" => Some(Self::Restore),
            _ => {
                if let Some(g) = gesture::Gesture::parse(line) {
                    return Some(Self::Gesture(g));
                }
                for (prefix, checked) in [
                    ("取消勾选", false),
                    ("勾选", true),
                    ("check ", true),
                    ("uncheck ", false),
                ] {
                    if let Some(s) = line.strip_prefix(prefix) {
                        return Some(Self::Check {
                            label: unquote(s)?.to_owned(),
                            checked,
                        });
                    }
                }
                if let Some(s) = line
                    .strip_prefix("切换到标签页")
                    .or_else(|| line.strip_prefix("选择标签页"))
                    .or_else(|| line.strip_prefix("select tab "))
                {
                    return Some(Self::SelectTab(unquote(s)?.to_owned()));
                }
                if let Some(s) = line.strip_prefix("点击").or_else(|| line.strip_prefix("click ")) {
                    let name = unquote(s.trim().strip_suffix("按钮").unwrap_or(s))?;
                    return Some(Self::Click(name.to_owned()));
                }
                let (field, value) = if let Some(s) = line.strip_prefix("输入").or_else(|| line.strip_prefix("type "))
                {
                    ("", s)
                } else {
                    let s = line.strip_prefix('在')?;
                    let (name, v) = s
                        .split_once("里输入")
                        .or_else(|| s.split_once("中输入"))
                        .or_else(|| s.split_once("输入"))?;
                    (unquote(name)?, v)
                };
                Some(Self::Fill {
                    field: field.to_string(),
                    value: unquote(value)?.to_owned(),
                })
            }
        }
    }
    pub fn resolve(&self, controls: &[Control]) -> Result<usize, Issue> {
        let (kind, name) = match self {
            Self::Click(n) => (Kind::Button, n),
            Self::Check { label, .. } => (Kind::Checkbox, label),
            Self::SelectTab(n) => (Kind::Tab, n),
            Self::Fill { field, .. } => (Kind::Field, field),
            _ => return Err(Issue::Missing),
        };
        let mut found = controls
            .iter()
            .enumerate()
            .filter(|(_, c)| c.kind == kind && (name.is_empty() || name == &c.name));
        let (index, _) = found.next().ok_or(Issue::Missing)?;
        if found.next().is_some() {
            return Err(Issue::Ambiguous);
        }
        Ok(index)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Issue {
    Stale,
    Missing,
    Ambiguous,
    Unavailable,
    Unconfirmed,
    NoTransition,
    SourceChanged,
    SourceMissing,
    FileUnverified,
    CannotTransfer,
    NoContent,
    Timeout,
    NoFrame,
    VisionUnavailable,
    NoBrain,
    SearchScope,
    ReadOnly,
    DuplicateDestination,
    MissingEffect,
    Model,
    InvalidPlan,
    Repeated,
    Limit,
    ModifierHeld,
    VisualStall,
}

/// Candidate selection never asks a provider for a password value.
pub fn eligible(password: Option<bool>, enabled: bool, offscreen: bool, same_process: bool) -> bool {
    password == Some(false) && enabled && !offscreen && same_process
}

/// Only the first of cancellation or submission can win. Late wakeups,
/// a second click and timeouts cannot turn into a second submission.
#[derive(Default)]
pub struct Gate(std::sync::atomic::AtomicU8);
impl Gate {
    const READY: u8 = 0;
    const SUBMITTED: u8 = 1;
    const CANCELLED: u8 = 2;
    // A question is reserved by the worker before its UI event is queued.
    // During this pause neither a new input claim nor a dictation interrupt
    // can succeed. Stop still sets the same cancellation bit as usual.
    const QUESTION: u8 = 4;

    fn transition(&self, from: u8, to: u8, failure: Issue) -> Result<(), Issue> {
        use std::sync::atomic::Ordering;
        self.0
            .compare_exchange(from, to, Ordering::AcqRel, Ordering::Acquire)
            .map(|_| ())
            .map_err(|_| failure)
    }
    pub fn submitted(&self) -> bool {
        self.0.load(std::sync::atomic::Ordering::Acquire) == Self::SUBMITTED
    }
    pub fn waiting(&self) -> bool {
        self.0.load(std::sync::atomic::Ordering::Acquire) == Self::READY
    }
    pub fn reserve_question(&self) -> Result<(), Issue> {
        self.transition(Self::READY, Self::QUESTION, Issue::Stale)
    }
    pub fn question_pending(&self) -> bool {
        self.0.load(std::sync::atomic::Ordering::Acquire) == Self::QUESTION
    }
    pub fn resume_after_reply(&self) -> Result<(), Issue> {
        self.transition(Self::QUESTION, Self::READY, Issue::Stale)
    }
    /// An ordinary voice interruption cancels this task. A question and
    /// voice interruption must never both win while the UI is catching up.
    pub fn cancel_for_voice(&self) -> bool {
        use std::sync::atomic::Ordering;
        self.0
            .fetch_update(Ordering::AcqRel, Ordering::Acquire, |state| {
                (state & Self::QUESTION == 0).then_some(state | Self::CANCELLED)
            })
            .is_ok()
    }
    pub fn claim(&self) -> Result<(), Issue> {
        self.transition(Self::READY, Self::SUBMITTED, Issue::Stale)
    }
    // Only the executor calls this after receiving a receipt. Cancellation
    // during the COM call must not unlock another step.
    pub fn received(&self) -> Result<(), Issue> {
        self.transition(Self::SUBMITTED, Self::READY, Issue::Unconfirmed)
    }
    pub fn cancel(&self) -> bool {
        use std::sync::atomic::Ordering;
        self.0.fetch_or(Self::CANCELLED, Ordering::AcqRel) & Self::SUBMITTED != 0
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pending_question_blocks_voice_and_input_but_never_stop() {
        let gate = Gate::default();
        assert!(gate.resume_after_reply().is_err());
        gate.reserve_question().unwrap();
        assert!(gate.reserve_question().is_err());
        assert!(!gate.cancel_for_voice());
        assert!(gate.question_pending());
        assert!(!gate.waiting() && !gate.submitted());
        assert!(gate.claim().is_err() && gate.received().is_err());
        gate.resume_after_reply().unwrap();
        assert!(gate.waiting() && gate.resume_after_reply().is_err());
        gate.reserve_question().unwrap();
        assert!(!gate.cancel());
        assert!(!gate.question_pending());
        assert!(gate.resume_after_reply().is_err());
        assert!(gate.claim().is_err());
    }

    #[test]
    fn ordinary_voice_interrupt_cannot_race_a_late_question_or_erase_a_submission() {
        for submitted in [false, true] {
            let gate = Gate::default();
            if submitted {
                gate.claim().unwrap();
                assert!(gate.reserve_question().is_err());
            }
            assert!(gate.cancel_for_voice());
            assert!(gate.reserve_question().is_err());
            assert!(!gate.waiting());
            assert_eq!(gate.cancel(), submitted);
            assert!(gate.received().is_err());
        }
    }

    #[test]
    fn worker_question_and_voice_hotkey_have_one_winner() {
        for _ in 0..8 {
            let gate = Gate::default();
            let start = std::sync::Barrier::new(2);
            std::thread::scope(|threads| {
                let question = threads.spawn(|| {
                    start.wait();
                    gate.reserve_question().is_ok()
                });
                start.wait();
                let voice = gate.cancel_for_voice();
                let reserved = question.join().unwrap();
                assert_ne!(voice, reserved);
                assert_eq!(gate.question_pending(), reserved);
                assert!(gate.claim().is_err());
            });
        }
    }

    #[test]
    fn cancelled_work_cannot_resume_and_submitted_work_cannot_retry() {
        let gate = Gate::default();
        assert!(gate.waiting());
        assert!(!gate.cancel());
        assert!(gate.claim().is_err());
        assert!(!gate.waiting());
        let gate = Gate::default();
        gate.claim().unwrap();
        assert!(gate.cancel());
        assert!(gate.received().is_err());
        assert!(gate.claim().is_err());
        assert!(gate.cancel());
    }
    #[test]
    fn named_tabs_and_explicit_checkbox_state() {
        assert_eq!(
            Action::parse("请勾选「仅看未读」"),
            Some(Action::Check {
                label: "仅看未读".into(),
                checked: true
            })
        );
        assert_eq!(
            Action::parse("取消勾选「仅看未读」"),
            Some(Action::Check {
                label: "仅看未读".into(),
                checked: false
            })
        );
        assert_eq!(
            Action::parse("切换到标签页「草稿」"),
            Some(Action::SelectTab("草稿".into()))
        );
        assert!(Action::parse("勾选").is_none());
    }
    #[test]
    fn only_an_explicit_single_step() {
        assert_eq!(Action::parse("请最大化当前窗口。"), Some(Action::Maximize));
        assert_eq!(Action::parse("点击搜索按钮。"), Some(Action::Click("搜索".into())));
        assert_eq!(
            Action::parse("点击「新建按钮」"),
            Some(Action::Click("新建按钮".into()))
        );
        assert_eq!(
            Action::parse("在「标题」里输入「明天下午三点开会。」"),
            Some(Action::Fill {
                field: "标题".into(),
                value: "明天下午三点开会。".into()
            })
        );
        assert_eq!(
            Action::parse("在输入框里输入明天下午三点开会。"),
            Some(Action::Fill {
                field: "输入框".into(),
                value: "明天下午三点开会".into()
            })
        );
        for bad in [
            "",
            "点击",
            "点击「」",
            "输入  ",
            "打开微信给某人发你好",
            "关闭窗口",
            "点击「确定」再点击「发送」",
            "最大化后最小化",
            "输入a\nb",
            "输入\u{202e}文本",
        ] {
            assert_eq!(Action::parse(bad), None, "{bad}");
        }
    }
    #[test]
    fn target_identity_and_foreground_must_still_match() {
        let t = Target {
            window: 11,
            pid: 13,
            created: 20,
            title: "草稿".into(),
            image: "app.exe".into(),
        };
        assert!(t.allowed(Some(&t), 99, 99));
        assert!(!t.allowed(None, 99, 99));
        assert!(!t.allowed(Some(&t), 11, 99));
        for changed in [
            Target {
                window: 12,
                ..t.clone()
            },
            Target { pid: 14, ..t.clone() },
            Target {
                created: 22,
                ..t.clone()
            },
            Target {
                title: "另一个".into(),
                ..t.clone()
            },
        ] {
            assert!(!t.allowed(Some(&changed), 99, 99));
        }
    }
    #[test]
    fn refuse_duplicates_and_substrings() {
        let f = Control {
            kind: Kind::Field,
            name: "正文".into(),
            id: "1".into(),
            bounds: [0, 0, 2, 3],
        };
        let b = Control {
            kind: Kind::Button,
            name: "搜索更多".into(),
            ..f.clone()
        };
        let actions = [f.clone(), b.clone()];
        assert_eq!(Action::parse("输入测试").unwrap().resolve(&actions), Ok(0));
        assert_eq!(
            Action::parse("点击搜索").unwrap().resolve(&actions),
            Err(Issue::Missing)
        );
        assert_eq!(
            Action::parse("输入测试").unwrap().resolve(&[f.clone(), f]),
            Err(Issue::Ambiguous)
        );
        assert_eq!(
            Action::parse("点击搜索更多").unwrap().resolve(&[b.clone(), b]),
            Err(Issue::Ambiguous)
        );
    }
    #[test]
    fn never_use_passwords_unknown_providers_hidden_or_foreign_controls() {
        assert!(eligible(Some(false), true, false, true));
        for (p, e, o, s) in [
            (Some(true), true, false, true),
            (None, true, false, true),
            (Some(false), false, false, true),
            (Some(false), true, true, true),
            (Some(false), true, false, false),
        ] {
            assert!(!eligible(p, e, o, s));
        }
    }
}
