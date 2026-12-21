//! Bounded, one-window planning. Observations are data, decisions are
//! proposals. Only the UI worker can re-resolve and commit an action.
use crate::desktop::{
    Action, Control, Gate, Issue, Kind, clean,
    gesture::{self, Gesture},
    recovery,
};
use crate::service::{Provider, Setup};
use freefall_client_core::{
    protocol::DEFAULT_BRAIN_URL,
    transport::{Incoming, Transport, WsTransport},
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::time::{Duration, Instant};

pub const MAX_STEPS: usize = 40;
pub const MAX_CONTROLS: usize = 100;
#[cfg(any(windows, test))]
const PROMPT: &str = include_str!("../../../src/freefall/window_prompt.txt");

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Mode {
    Guide,
    Review,
    AutoFill,
}
impl Mode {
    pub fn confirm(self, action: &Action) -> bool {
        !(self == Self::AutoFill && matches!(action, Action::Fill { .. }))
    }

    pub fn review_step(self, action: &Action, after: Option<&crate::desktop::readiness::After>) -> bool {
        self.confirm(action) || matches!(after, Some(crate::desktop::readiness::After::Invoked(_)))
    }
}
#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "lowercase", deny_unknown_fields)]
enum Decision {
    Click {
        id: usize,
    },
    Check {
        id: usize,
        checked: bool,
    },
    Tab {
        id: usize,
    },
    Fill {
        id: usize,
        text: String,
    },
    Guide {
        id: usize,
        text: String,
    },
    #[serde(rename = "guide_point")]
    GuidePoint {
        x: i32,
        y: i32,
        text: String,
    },
    Point {
        x: i32,
        y: i32,
        label: String,
    },
    Drag {
        x: i32,
        y: i32,
        x2: i32,
        y2: i32,
        label: String,
    },
    Scroll {
        x: i32,
        y: i32,
        dy: i32,
        label: String,
    },
    Press {
        key: String,
        label: String,
    },
    Answer {
        text: String,
    },
    Finish {
        text: String,
    },
    Invalid {},
}

#[derive(PartialEq, Debug)]
pub enum Next {
    Act(Action),
    Gesture(Gesture, String),
    Guide(usize, String),
    GuidePoint([i32; 2], String),
    Reply(String),
}

pub struct Task {
    goal: String,
    mode: Mode,
    pictures: bool,
    allow_gestures: bool,
    history: Vec<String>,
    applied: Vec<Action>,
    recovery: recovery::Tracker,
}
impl Task {
    pub fn new(goal: &str, mode: Mode) -> Result<Self, Issue> {
        if goal.trim().is_empty() || goal.chars().count() > 1800 || !clean(goal) {
            return Err(Issue::InvalidPlan);
        }
        Ok(Self {
            goal: goal.to_owned(),
            mode,
            pictures: false,
            allow_gestures: false,
            history: vec![],
            applied: vec![],
            recovery: recovery::Tracker::default(),
        })
    }
    pub fn with_visual(mut self, pictures: bool, allow_gestures: bool) -> Self {
        self.pictures = pictures;
        self.allow_gestures = allow_gestures && self.mode != Mode::Guide;
        self
    }
    pub fn turn(&self) -> usize {
        self.history.len() + 1
    }
    pub fn max_turns(&self) -> usize {
        MAX_STEPS + 1 + recovery::MAX_RECOVERIES
    }
    pub fn recoveries(&self) -> usize {
        self.recovery.count()
    }
    pub fn annotate_last(&mut self, note: &str) {
        if let Some(last) = self.history.last_mut()
            && !note.trim().is_empty()
            && clean(note)
        {
            let combined = format!("{last} {note}");
            *last = combined.chars().take(800).collect();
        }
    }
    pub fn recover(&mut self, gate: &Gate, stage: recovery::Stage, issue: Issue, detail: &str) -> recovery::Decision {
        let decision = self.recovery.handle(gate, stage, issue, detail);
        if let recovery::Decision::Replan(ref note) = decision {
            if stage == recovery::Stage::AfterClick
                && let Some(last) = self.history.last_mut()
            {
                let combined = format!("{last}; {note}");
                *last = combined.chars().take(800).collect();
            } else {
                self.history.push(note.chars().take(800).collect());
            }
        }
        decision
    }
    pub fn eligible_gestures(&self) -> Vec<&'static str> {
        let mut ops = Vec::new();
        if self.pictures {
            ops.push("guide_point");
        }
        if self.mode != Mode::Guide && self.allow_gestures && self.applied.len() < MAX_STEPS {
            if self.pictures {
                ops.extend_from_slice(&["point", "drag", "scroll"]);
            }
            ops.push("press");
        }
        ops
    }
    fn eligible_action(&self, control: &Control, list: &[Control]) -> Option<&'static str> {
        if self.mode == Mode::Guide || self.applied.len() >= MAX_STEPS {
            return None;
        }
        // Resolve against the complete native list, including names omitted beyond the wire limit.
        if list
            .iter()
            .filter(|c| c.kind == control.kind && (control.name.is_empty() || c.name == control.name))
            .take(2)
            .count()
            != 1
        {
            return None;
        }
        let name = &control.name;
        let used = self.applied.iter().any(|a| match (control.kind, a) {
            (Kind::Field, Action::Fill { field, .. }) => name == field,
            (Kind::Button, Action::Click(n)) | (Kind::Tab, Action::SelectTab(n)) => name == n,
            // An explicit change to the opposite state may still be valid.
            _ => false,
        });
        if used {
            return None;
        }
        match control.kind {
            Kind::Field => Some("fill"),
            _ if name.trim().is_empty() => None,
            Kind::Checkbox => Some("check"),
            Kind::Tab => Some("tab"),
            Kind::Button => Some("click"),
        }
    }

    pub fn observation(&self, list: &[Control]) -> Value {
        let mut caps: std::collections::BTreeMap<&str, Vec<usize>> = Default::default();
        let items: Vec<_> = list
            .iter()
            .take(MAX_CONTROLS)
            .enumerate()
            .map(|(i, c)| {
                caps.entry("guide").or_default().push(i + 1);
                if let Some(op) = self.eligible_action(c, list) {
                    caps.entry(op).or_default().push(i + 1);
                }
                json!({
                    "id":i+1,"kind":c.kind.wire(),"name":c.name
                })
            })
            .collect();
        let mut state = json!({"goal":self.goal,"mode":if self.mode==Mode::Guide{"guide"}else{"act"},"controls":items,"history":self.history,"capabilities":caps});
        let gestures = self.eligible_gestures();
        if !gestures.is_empty() {
            state["gestures"] = json!(gestures);
        }
        if self.recovery.count() > 0 {
            state["recovery"] = json!({
                "count": self.recovery.count(),
                "remaining": self.recovery.remaining(),
                "last_reason": self.recovery.last_reason().unwrap_or(""),
            });
        }
        state
    }
    pub fn decide(&self, raw: &str, list: &[Control]) -> Result<Next, Issue> {
        if raw.len() > 20000 {
            return Err(Issue::InvalidPlan);
        }
        let raw = raw.trim();
        let raw = raw
            .strip_prefix("```json")
            .and_then(|s| s.strip_suffix("```"))
            .unwrap_or(raw)
            .trim();
        let proposal: Decision = serde_json::from_str(raw).map_err(|_| Issue::InvalidPlan)?;
        let control = |id: usize| {
            list.get(..list.len().min(MAX_CONTROLS))
                .and_then(|l| l.get(id.wrapping_sub(1)))
                .ok_or(Issue::Missing)
        };
        let valid = |s: &str| !s.trim().is_empty() && s.chars().count() <= 512 && clean(s);
        let valid_label = |s: &str| !s.trim().is_empty() && s.chars().count() <= 150 && clean(s);
        let (id, action) = match proposal {
            Decision::Guide { id, text } if valid(&text) => {
                control(id)?;
                return Ok(Next::Guide(id - 1, text));
            }
            Decision::GuidePoint { x, y, text } if self.pictures && valid(&text) => {
                if !(1..1000).contains(&x) || !(1..1000).contains(&y) {
                    return Err(Issue::InvalidPlan);
                }
                return Ok(Next::GuidePoint([x, y], text));
            }
            Decision::Point { x, y, label }
                if self.mode != Mode::Guide && self.allow_gestures && self.pictures && valid_label(&label) =>
            {
                let g = Gesture::point([x, y])?;
                return self.check_gesture(g, label);
            }
            Decision::Drag { x, y, x2, y2, label }
                if self.mode != Mode::Guide && self.allow_gestures && self.pictures && valid_label(&label) =>
            {
                let g = Gesture::drag([x, y], [x2, y2])?;
                return self.check_gesture(g, label);
            }
            Decision::Scroll { x, y, dy, label }
                if self.mode != Mode::Guide && self.allow_gestures && self.pictures && valid_label(&label) =>
            {
                let g = Gesture::scroll([x, y], dy)?;
                return self.check_gesture(g, label);
            }
            Decision::Press { key, label }
                if self.mode != Mode::Guide && self.allow_gestures && valid_label(&label) =>
            {
                let g = Gesture::key(&key)?;
                return self.check_gesture(g, label);
            }
            Decision::Invalid {} => return Err(Issue::InvalidPlan),
            Decision::Finish { .. } if self.mode == Mode::Guide => return Err(Issue::InvalidPlan),
            Decision::Finish { text } | Decision::Answer { text }
                if !text.trim().is_empty()
                    && text.chars().count() <= 4000
                    && clean(&text.replace(['\n', '\r', '\t'], " ")) =>
            {
                return Ok(Next::Reply(text));
            }
            Decision::Check { id, checked } if control(id)?.kind == Kind::Checkbox => (
                id,
                Action::Check {
                    label: control(id)?.name.clone(),
                    checked,
                },
            ),
            Decision::Tab { id } if control(id)?.kind == Kind::Tab => {
                (id, Action::SelectTab(control(id)?.name.clone()))
            }
            Decision::Click { id } if control(id)?.kind == Kind::Button => {
                (id, Action::Click(control(id)?.name.clone()))
            }
            Decision::Fill { id, text } if control(id)?.kind == Kind::Field && valid(&text) => (
                id,
                Action::Fill {
                    field: control(id)?.name.clone(),
                    value: text,
                },
            ),
            _ => return Err(Issue::InvalidPlan),
        };
        if self.mode == Mode::Guide {
            return Err(Issue::InvalidPlan);
        }
        if self.applied.len() >= MAX_STEPS {
            return Err(Issue::Limit);
        }
        if action.resolve(list)? != id - 1 {
            return Err(Issue::Stale);
        }
        if self.applied.contains(&action) || self.eligible_action(control(id)?, list).is_none() {
            return Err(Issue::Repeated);
        }
        Ok(Next::Act(action))
    }

    fn check_gesture(&self, g: Gesture, label: String) -> Result<Next, Issue> {
        if self.applied.len() >= MAX_STEPS {
            return Err(Issue::Limit);
        }
        let action = Action::Gesture(g.clone());
        // Never repeat the exact same point click or drag twice; scrolling or navigation keys may repeat up to MAX_STEPS.
        if matches!(g, Gesture::Point(_) | Gesture::Drag(_, _) | Gesture::Stroke(_)) && self.applied.contains(&action) {
            return Err(Issue::Repeated);
        }
        let _ = gesture::SAFE_KEYS;
        Ok(Next::Gesture(g, label))
    }

    pub fn receipt(&mut self, action: Action) {
        let line = match &action {
            Action::Fill { field, value } => format!("verified fill {field:?} = {value:?}"),
            Action::Check { label, checked } => format!("verified checkbox {label:?} checked={checked}"),
            Action::SelectTab(name) => format!("verified selected tab {name:?}"),
            Action::Click(name) => format!("invoked {name:?} once, effect unverified"),
            Action::Gesture(Gesture::Point([x, y])) => {
                format!("performed visual click at ({x},{y}), effect unverified")
            }
            Action::Gesture(Gesture::Drag([x, y], [x2, y2])) => {
                format!("performed visual drag ({x},{y})->({x2},{y2}), effect unverified")
            }
            Action::Gesture(Gesture::Stroke(points)) => {
                format!("performed one stroke with {} points, effect unverified", points.len())
            }
            Action::Gesture(Gesture::Scroll([x, y], dy)) => {
                format!("performed visual scroll at ({x},{y}) dy={dy}, effect unverified")
            }
            Action::Gesture(Gesture::Key(k)) => format!("pressed navigation key {k:?}, effect unverified"),
            _ => unreachable!(),
        };
        self.history.push(line.chars().take(800).collect());
        self.applied.push(action);
        self.recovery.reset_streak();
    }
}

fn base64(data: &[u8]) -> String {
    const B: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(4 * data.len().div_ceil(3));
    for c in data.chunks(3) {
        let n = u32::from_be_bytes([0, c[0], *c.get(1).unwrap_or(&0), *c.get(2).unwrap_or(&0)]);
        for i in 0..4 {
            out.push(if i > c.len() {
                '='
            } else {
                B[((n >> (18 - i * 6)) & 63) as usize] as char
            });
        }
    }
    out
}

#[cfg(any(windows, test))]
fn direct(setup: &Setup, state: &Value, jpeg: Option<&str>) -> Vec<u8> {
    let text = state.to_string();
    let content = match jpeg {
        Some(b64) => {
            json!([{"type":"text","text":text},{"type":"image_url","image_url":{"url":format!("data:image/jpeg;base64,{b64}")}}])
        }
        None => json!(text),
    };
    let mut v = json!({"model":setup.model,"stream":false,"max_tokens":1500,
        "messages":[{"role":"system","content":PROMPT},{"role":"user","content":content}]});
    if setup.provider == Provider::DeepSeek {
        v["thinking"] = json!({"type":"disabled"});
    }
    v.to_string().into_bytes()
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Negotiated {
    pub v2: bool,
    pub gestures: bool,
    pub recovery: bool,
}

pub struct Planner {
    setup: Setup,
    socket: Option<Box<dyn Transport + Send>>,
    bundled: bool,
    negotiated: Option<Negotiated>,
    pictures: bool,
}
fn receive(socket: &mut (impl Transport + ?Sized), gate: &Gate, timeout: u64) -> Result<String, Issue> {
    let start = Instant::now();
    loop {
        if !gate.waiting() {
            return Err(Issue::Stale);
        }
        if start.elapsed() > Duration::from_secs(timeout) {
            return Err(Issue::Timeout);
        }
        match socket.recv(Duration::from_millis(100)) {
            Ok(Some(Incoming::Text(raw))) if raw.len() <= 40000 => return Ok(raw),
            Ok(None) => continue,
            _ => return Err(Issue::Model),
        }
    }
}

fn negotiate(raw: &str, pictures: bool) -> Result<Negotiated, Issue> {
    let hello: Value = serde_json::from_str(raw).map_err(|_| Issue::Model)?;
    if hello == json!({"window":1}) {
        return Ok(Negotiated {
            v2: false,
            gestures: false,
            recovery: false,
        });
    }
    let obj = hello.as_object().ok_or(Issue::Model)?;
    if obj.get("window") != Some(&json!(2)) {
        return Err(Issue::Model);
    }
    let images = obj.get("images").and_then(Value::as_bool).ok_or(Issue::Model)?;
    let (gestures, recovery) = if obj.len() == 2 {
        (false, false)
    } else if obj.len() == 4 {
        let g = obj.get("gestures").and_then(Value::as_bool).ok_or(Issue::Model)?;
        let r = obj.get("recovery").and_then(Value::as_bool).ok_or(Issue::Model)?;
        (g, r)
    } else {
        return Err(Issue::Model);
    };
    if pictures && !images {
        return Err(Issue::VisionUnavailable);
    }
    Ok(Negotiated {
        v2: true,
        gestures,
        recovery,
    })
}

impl Planner {
    pub fn new(setup: Setup, pictures: bool) -> Result<Self, Issue> {
        setup.validate().map_err(|_| Issue::Model)?;
        if setup.provider == Provider::Sample || pictures && setup.provider == Provider::DeepSeek {
            return Err(Issue::Model);
        }
        let bundled = setup.provider == Provider::ChatGPT;
        Ok(Self {
            setup,
            socket: None,
            bundled,
            negotiated: None,
            pictures,
        })
    }
    pub fn bundled(setup: Setup, pictures: bool) -> Result<Self, Issue> {
        if setup.provider.endpoint().is_none() && setup.provider != Provider::ChatGPT {
            return Err(Issue::Model);
        }
        let mut planner = Self::new(setup, pictures)?;
        planner.bundled = true;
        Ok(planner)
    }
    pub fn shared(socket: WsTransport, pictures: bool) -> Self {
        Self {
            setup: Setup {
                provider: Provider::Existing,
                model: String::new(),
                key: String::new(),
            },
            socket: Some(Box::new(socket)),
            bundled: false,
            negotiated: None,
            pictures,
        }
    }
    // Negotiate before any window image is requested. Legacy providers remain usable.
    pub fn prepare(&mut self, gate: &Gate) -> Result<(), Issue> {
        if !gate.waiting() {
            return Err(Issue::Stale);
        }
        if (!self.bundled && self.setup.provider != Provider::Existing) || self.negotiated.is_some() {
            return Ok(());
        }
        if self.socket.is_none() {
            self.socket = Some(if self.bundled {
                let worker = crate::portable::Worker::start(&self.setup)?;
                self.setup.key.clear();
                Box::new(worker)
            } else {
                Box::new(WsTransport::window(DEFAULT_BRAIN_URL, Duration::from_secs(4)).map_err(|_| Issue::Model)?)
            });
        }
        let hello = receive(
            self.socket.as_deref_mut().ok_or(Issue::Model)?,
            gate,
            if self.bundled { 15 } else { 5 },
        )?;
        self.negotiated = Some(negotiate(&hello, self.pictures)?);
        Ok(())
    }

    pub fn supports_recovery(&self) -> bool {
        if !self.bundled && self.setup.provider != Provider::Existing {
            return true;
        }
        self.negotiated.is_some_and(|n| n.recovery)
    }

    pub fn supports_gestures(&self) -> bool {
        if !self.bundled && self.setup.provider != Provider::Existing {
            return true;
        }
        self.negotiated.is_some_and(|n| n.gestures)
    }

    pub fn decide(&mut self, task: &Task, list: &[Control], jpeg: Option<&[u8]>, gate: &Gate) -> Result<Next, Issue> {
        if !gate.waiting() {
            return Err(Issue::Stale);
        }
        if jpeg.is_some() != self.pictures || jpeg.is_some_and(|bytes| bytes.is_empty() || bytes.len() > 2_000_000) {
            return Err(Issue::NoFrame);
        }
        self.prepare(gate)?;
        let mut state = task.observation(list);
        let jpeg = jpeg.map(base64);
        let raw = if self.bundled || self.setup.provider == Provider::Existing {
            let negotiated = self.negotiated.ok_or(Issue::Model)?;
            let socket = self.socket.as_deref_mut().ok_or(Issue::Model)?;
            let obj = state.as_object_mut().ok_or(Issue::Model)?;
            if !negotiated.v2 {
                obj.remove("capabilities");
            }
            if !negotiated.gestures {
                obj.remove("gestures");
            }
            if !negotiated.recovery {
                obj.remove("recovery");
            }
            if !gate.waiting() {
                return Err(Issue::Stale);
            }
            socket
                .send_text(json!({"turn":task.turn(),"state":state,"jpeg":jpeg}).to_string())
                .map_err(|_| Issue::Model)?;
            #[derive(Deserialize)]
            #[serde(deny_unknown_fields)]
            struct Envelope {
                turn: usize,
                decision: Value,
            }
            let response: Envelope = serde_json::from_str(&receive(socket, gate, 53)?).map_err(|_| Issue::Model)?;
            if response.turn != task.turn() {
                return Err(Issue::Stale);
            }
            response.decision.to_string()
        } else {
            #[cfg(windows)]
            {
                let payload = direct(&self.setup, &state, jpeg.as_deref());
                if !gate.waiting() {
                    return Err(Issue::Stale);
                }
                crate::service_http::request(&self.setup, payload).map_err(|_| Issue::Model)?
            }
            #[cfg(not(windows))]
            return Err(Issue::Model);
        };
        if !gate.waiting() {
            return Err(Issue::Stale);
        }
        task.decide(&raw, list)
    }
}

/// Literal local chains are deliberately small. Do not split quoted text or
/// treat an arbitrary model string as a local command sequence.
pub fn local_steps(line: &str) -> Option<Vec<Action>> {
    if line.chars().count() > 1800 || !clean(line) {
        return None;
    }
    let mut quoted = None;
    let mut start = 0;
    let mut steps = Vec::new();
    for (i, c) in line.char_indices() {
        if i < start {
            continue;
        }
        if let Some(end) = quoted {
            if c == end {
                quoted = None;
            }
            continue;
        }
        quoted = match c {
            '「' => Some('」'),
            '“' => Some('”'),
            '"' => Some('"'),
            _ => None,
        };
        if let Some(sep) = ["，然后", "，接着", "，再", "；", ";", " then "]
            .iter()
            .find(|s| line[i..].starts_with(**s))
        {
            steps.push(Action::parse(
                line[start..i]
                    .trim()
                    .strip_prefix('先')
                    .unwrap_or(line[start..i].trim()),
            )?);
            start = i + sep.len();
        }
    }
    if quoted.is_some() {
        return None;
    }
    steps.push(Action::parse(&line[start..])?);
    if steps.len() > MAX_STEPS || steps.iter().enumerate().any(|(i, a)| steps[..i].contains(a)) {
        return None;
    }
    Some(steps)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn chatgpt_always_uses_the_private_planner_and_refuses_keys() {
        let setup = || Setup {
            provider: Provider::ChatGPT,
            model: String::new(),
            key: String::new(),
        };
        assert!(Planner::new(setup(), true).unwrap().bundled);
        assert!(Planner::bundled(setup(), false).unwrap().bundled);
        let mut bad = setup();
        bad.key = "do-not-use".into();
        assert!(Planner::new(bad, false).is_err());
    }

    #[test]
    fn new_control_after_a_button_does_not_authorize_silent_fill() {
        use crate::desktop::readiness::After;
        let fill = Action::Fill {
            field: "关键词".into(),
            value: "周五".into(),
        };
        assert!(!Mode::AutoFill.review_step(&fill, None));
        assert!(!Mode::AutoFill.review_step(&fill, Some(&After::Verified)));
        assert!(Mode::AutoFill.review_step(&fill, Some(&After::Invoked(sample()))));
        assert!(Mode::Review.review_step(&fill, None));
    }

    fn sample() -> Vec<Control> {
        [("关键词", Kind::Field), ("搜索", Kind::Button)]
            .into_iter()
            .map(|(n, k)| Control {
                kind: k,
                name: n.into(),
                id: "HIDDEN".into(),
                bounds: [982, 0, 7, 8],
            })
            .collect()
    }
    #[test]
    fn window_negotiation_keeps_v1_and_rejects_unavailable_vision() {
        assert_eq!(
            negotiate(r#"{"window":1}"#, false),
            Ok(Negotiated {
                v2: false,
                gestures: false,
                recovery: false
            })
        );
        assert_eq!(
            negotiate(r#"{"window":2,"images":true}"#, true),
            Ok(Negotiated {
                v2: true,
                gestures: false,
                recovery: false
            })
        );
        assert_eq!(
            negotiate(r#"{"window":2,"images":true,"gestures":true,"recovery":true}"#, true),
            Ok(Negotiated {
                v2: true,
                gestures: true,
                recovery: true
            })
        );
        assert_eq!(
            negotiate(r#"{"window":2,"images":false}"#, true),
            Err(Issue::VisionUnavailable)
        );
        assert_eq!(
            negotiate(r#"{"window":2,"images":false}"#, false),
            Ok(Negotiated {
                v2: true,
                gestures: false,
                recovery: false
            })
        );
        for invalid in [
            r#"{"window":2}"#,
            r#"{"window":3,"images":true}"#,
            r#"{"window":2,"images":"yes"}"#,
            r#"{"window":2,"images":true,"gestures":true}"#,
            r#"{"window":2,"images":true,"gestures":"yes","recovery":true}"#,
        ] {
            assert_eq!(negotiate(invalid, false), Err(Issue::Model));
        }
    }

    #[test]
    fn visual_gestures_require_opt_in_and_images_and_block_duplicate_clicks() {
        let list = sample();
        let plain = Task::new("点击图标", Mode::Review).unwrap();
        assert!(plain.observation(&list).get("gestures").is_none());
        assert_eq!(
            plain.decide(r#"{"op":"point","x":500,"y":300,"label":"图标"}"#, &list),
            Err(Issue::InvalidPlan)
        );

        let no_pic = Task::new("按导航键", Mode::Review).unwrap().with_visual(false, true);
        assert_eq!(no_pic.observation(&list)["gestures"], json!(["press"]));
        assert_eq!(
            no_pic.decide(r#"{"op":"point","x":500,"y":300,"label":"图标"}"#, &list),
            Err(Issue::InvalidPlan)
        );
        assert_eq!(
            no_pic.decide(r#"{"op":"press","key":"PageDown","label":"下一页"}"#, &list),
            Ok(Next::Gesture(Gesture::Key("pagedown"), "下一页".into()))
        );

        let mut visual = Task::new("视觉点击画笔", Mode::AutoFill)
            .unwrap()
            .with_visual(true, true);
        assert_eq!(
            visual.observation(&list)["gestures"],
            json!(["guide_point", "point", "drag", "scroll", "press"])
        );
        let Next::Gesture(g, label) = visual
            .decide(r#"{"op":"point","x":400,"y":250,"label":"画笔"}"#, &[])
            .unwrap()
        else {
            panic!("expected gesture");
        };
        assert_eq!(label, "画笔");
        assert!(Mode::AutoFill.confirm(&Action::Gesture(g.clone())));
        visual.receipt(Action::Gesture(g));
        assert_eq!(
            visual.decide(r#"{"op":"point","x":400,"y":250,"label":"画笔"}"#, &[]),
            Err(Issue::Repeated)
        );
        assert!(matches!(
            visual.decide(r#"{"op":"drag","x":100,"y":100,"x2":600,"y2":600,"label":"画线"}"#, &[]),
            Ok(Next::Gesture(Gesture::Drag([100, 100], [600, 600]), _))
        ));
        let guide = Task::new("在哪里", Mode::Guide).unwrap().with_visual(true, true);
        assert_eq!(guide.observation(&[])["gestures"], json!(["guide_point"]));
        assert_eq!(
            guide.decide(r#"{"op":"point","x":400,"y":250,"label":"画笔"}"#, &[]),
            Err(Issue::InvalidPlan)
        );
        assert_eq!(
            guide.decide(r#"{"op":"guide_point","x":400,"y":250,"text":"点这里"}"#, &[]),
            Ok(Next::GuidePoint([400, 250], "点这里".into()))
        );
    }

    #[test]
    fn recovery_records_history_preserves_applied_and_enforces_budget() {
        let mut task = Task::new("填入并点击", Mode::Review).unwrap();
        let list = sample();
        let gate = Gate::default();
        task.receipt(Action::Click("搜索".into()));
        assert_eq!(task.turn(), 2);
        // AfterClick annotates the click receipt so history.len() stays aligned with the next wire turn (2).
        let d1 = task.recover(&gate, recovery::Stage::AfterClick, Issue::NoTransition, "");
        assert!(matches!(d1, recovery::Decision::Replan(_)));
        assert_eq!(task.turn(), 2);
        let obs = task.observation(&list);
        assert_eq!(obs["recovery"]["count"], 1);
        assert_eq!(obs["recovery"]["remaining"], recovery::MAX_RECOVERIES - 1);
        assert!(obs["history"][0].as_str().unwrap().contains("no new UIA control"));
        // Previously committed click is STILL blocked from repeating!
        assert_eq!(task.decide(r#"{"op":"click","id":2}"#, &list), Err(Issue::Repeated));
        // ModelProposal pushes a new turn entry (turn advances 2 -> 3).
        let d2 = task.recover(&gate, recovery::Stage::ModelProposal, Issue::Repeated, "搜索");
        assert!(matches!(d2, recovery::Decision::Replan(_)));
        assert_eq!(task.turn(), 3);
        for _ in 2..recovery::MAX_RECOVERIES {
            let again = task.recover(&gate, recovery::Stage::BeforeCommit, Issue::Unavailable, "关键词");
            assert!(matches!(again, recovery::Decision::Replan(_)));
        }
        // Budget exhausted.
        let last = task.recover(&gate, recovery::Stage::BeforeCommit, Issue::Missing, "关键词");
        assert_eq!(last, recovery::Decision::Stop(Issue::Missing));
    }

    #[test]
    fn capabilities_are_scoped_to_the_current_observation() {
        let mut t = Task::new("填入内容", Mode::Review).unwrap();
        let mut controls = sample();
        assert_eq!(
            t.observation(&controls)["capabilities"],
            json!({"fill":[1],"click":[2],"guide":[1,2]})
        );
        t.receipt(Action::Fill {
            field: "关键词".into(),
            value: "周五".into(),
        });
        controls.reverse();
        assert_eq!(
            t.observation(&controls)["capabilities"],
            json!({"click":[1],"guide":[1,2]})
        );
        assert_eq!(
            t.decide(r#"{"op":"fill","id":2,"text":"另一个值"}"#, &controls),
            Err(Issue::Repeated)
        );
        let guide = Task::new("在哪里", Mode::Guide).unwrap();
        assert_eq!(guide.observation(&controls)["capabilities"], json!({"guide":[1,2]}));
        assert_eq!(
            guide.decide(r#"{"op":"finish","text":"完成"}"#, &controls),
            Err(Issue::InvalidPlan)
        );
        assert_eq!(guide.observation(&[])["capabilities"], json!({}));
        controls.resize(MAX_CONTROLS, controls[1].clone());
        controls.push(controls[0].clone());
        assert!(t.observation(&controls)["capabilities"].get("click").is_none());
    }

    #[test]
    fn narrow_context_and_opt_in_vision() {
        let task = Task::new("帮我", Mode::Review).unwrap();
        let obs = task.observation(&sample());
        let setup = Setup {
            provider: Provider::OpenRouter,
            key: "SECRET".into(),
            model: "example".into(),
        };
        let text = String::from_utf8(direct(&setup, &obs, None)).unwrap();
        for s in ["SECRET", "HIDDEN", "982", "image_url"] {
            assert!(!text.contains(s));
        }
        assert!(text.contains("关键词"));
        assert_eq!(base64(b"abcde"), "YWJjZGU=");
        assert_eq!(base64(b"x"), "eA==");
        let v: Value = serde_json::from_slice(&direct(&setup, &obs, Some("YWJj"))).unwrap();
        assert_eq!(
            v["messages"][1]["content"][1]["image_url"]["url"],
            "data:image/jpeg;base64,YWJj"
        );
        let mut p = Planner::new(setup, true).unwrap();
        assert_eq!(p.decide(&task, &sample(), None, &Gate::default()), Err(Issue::NoFrame));
    }
    #[test]
    fn exact_target_only_and_no_guide_mutations() {
        let task = Task::new("帮我", Mode::Review).unwrap();
        let list = sample();
        for reply in [
            r#"{"op":"click","id":0}"#,
            r#"{"op":"fill","id":2,"text":"x"}"#,
            r#"{"op":"click","id":2,"x":123}"#,
            r#"{"op":"exec","text":"foo"}"#,
            r#"{"op":"fill","id":1,"text":"\u0000"}"#,
            r#"[{"op":"click","id":2}]"#,
        ] {
            assert!(task.decide(reply, &list).is_err());
        }
        let hit = r#"{"op":"click","id":2}"#;
        let mut dup = list.clone();
        dup.push(list[1].clone());
        assert_eq!(task.decide(hit, &dup), Err(Issue::Ambiguous));
        let guide = Task::new("在哪里", Mode::Guide).unwrap();
        assert_eq!(guide.decide(hit, &list), Err(Issue::InvalidPlan));
        assert!(matches!(
            guide.decide(r#"{"op":"guide","id":2,"text":"点击这里"}"#, &list),
            Ok(Next::Guide(1, _))
        ));
        assert!(Mode::AutoFill.confirm(&Action::Click("发送".into())));
    }
    #[test]
    fn settings_and_tabs_require_correct_type_and_confirmation() {
        let mut list = sample();
        list[0].kind = Kind::Checkbox;
        list[1].kind = Kind::Tab;
        let t = Task::new("勾选关键词", Mode::AutoFill).unwrap();
        for request in [r#"{"op":"check","id":1,"checked":false}"#, r#"{"op":"tab","id":2}"#] {
            let Next::Act(a) = t.decide(request, &list).unwrap() else {
                panic!()
            };
            assert!(Mode::AutoFill.confirm(&a));
        }
        for request in [
            r#"{"op":"check","id":2,"checked":true}"#,
            r#"{"op":"check","id":1}"#,
            r#"{"op":"tab","id":1}"#,
        ] {
            assert_eq!(t.decide(request, &list), Err(Issue::InvalidPlan));
        }
    }
    #[test]
    fn two_fresh_turns_and_never_repeat() {
        let mut task = Task::new("填内容并点击搜索", Mode::Review).unwrap();
        let list = sample();
        let Next::Act(input) = task.decide(r#"{"op":"fill","id":1,"text":"开会"}"#, &list).unwrap() else {
            panic!()
        };
        assert!(Mode::Review.confirm(&input));
        assert!(!Mode::AutoFill.confirm(&input));
        task.receipt(input);
        let hit = r#"{"op":"click","id":2}"#;
        let Next::Act(click) = task.decide(hit, &list).unwrap() else {
            panic!()
        };
        task.receipt(click);
        assert_eq!(task.turn(), 3);
        assert_eq!(task.decide(hit, &list), Err(Issue::Repeated));
        let mut next = list.clone();
        next.reverse();
        assert!(task.decide(hit, &next).is_err());
        assert_eq!(task.observation(&next)["history"].as_array().unwrap().len(), 2);
        assert!(matches!(
            task.decide(r#"{"op":"finish","text":"已填好"}"#, &next),
            Ok(Next::Reply(_))
        ));
    }
    #[test]
    fn turn_budget_leaves_room_for_the_final_answer() {
        let mut t = Task::new("逐项核对", Mode::Review).unwrap();
        for i in 0..MAX_STEPS {
            t.receipt(Action::Click(format!("test{i}")));
        }
        assert_eq!(t.observation(&sample())["capabilities"], json!({"guide":[1,2]}));
        assert_eq!(t.decide(r#"{"op":"click","id":2}"#, &sample()), Err(Issue::Limit));
        assert!(matches!(
            t.decide(r#"{"op":"finish","text":"请检查"}"#, &sample()),
            Ok(Next::Reply(_))
        ));
        let gate = Gate::default();
        gate.claim().unwrap();
        gate.received().unwrap();
        assert!(gate.waiting());
        assert!(!gate.cancel());
        assert!(gate.claim().is_err());
    }

    #[test]
    fn literal_steps_do_not_split_user_text() {
        let list = local_steps("先输入「开会，然后回家」，再点击搜索按钮。").unwrap();
        assert_eq!(list.len(), 2);
        assert_eq!(
            list[0],
            Action::Fill {
                field: String::new(),
                value: "开会，然后回家".into()
            }
        );
        assert!(local_steps("点击搜索，然后点击搜索").is_none());
        assert!(local_steps("点击搜索，然后发给张三").is_none());
        assert!(local_steps("输入「未结束").is_none());
        assert!(local_steps("type test then then click OK").is_none());
        assert!(local_steps("输入我，然后勾选「标记」，再点击搜索按钮").is_some());
    }
}
