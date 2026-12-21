//! GUI version of a v1 session, scoped to one explicitly selected window.
//! The owner supplies exactly that window's observations, checks identity and
//! focus three times, and performs approved actions. There is deliberately no
//! display capture, clipboard, generic keyboard, URL or launch backend here.
mod guide;
mod lane;
mod steer;
use super::transmit;
use crate::lines::{self, Button, Line};
use crate::media::{self, MediaKind};
use crate::protocol::*;
use crate::transport::{Incoming, Transport};
pub use guide::Guide;
pub use lane::LaneTag;
use serde::Serialize;
use serde_json::json;
use std::collections::HashSet;
use std::time::{Duration, Instant};

mod question;
pub use question::Question;
mod source;
mod stroke;

#[derive(Debug, PartialEq)]
pub enum Update {
    Ready,
    Progress,
    Say(String),
    Question(Question),
    Review(ConfirmRequest),
    Execute {
        command: WireCommand,
        line: Line,
        approved: bool,
    },
    Done,
}

pub struct WindowClient<T: Transport> {
    pipe: T,
    steer: steer::State,
    lane: Option<LaneTag>,
    paused_at: Option<u32>,
    task_id: Option<serde_json::Value>,
    started: Instant,
    id: u64,
    session: Option<String>,
    mode: Mode,
    pictures: bool,
    drawing: bool,
    strokes: bool,
    questions: question::State,
    source: Option<source::Lookup>,
    overlay: bool,
    seq: u32,
    table_seq: u32,
    size: [u32; 2],
    controls: Vec<AxElement>,
    sent: bool,
    reviewing: Option<ConfirmRequest>,
    approval: Option<ConfirmRequest>,
    in_flight: Option<String>,
    used: HashSet<String>,
    closed: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Feature {
    Basic,
    Steering,
    Questions,
    QuestionsAndSteering,
    Drawing,
    Strokes,
}

impl<T: Transport> WindowClient<T> {
    pub fn begin(pipe: T, app: &str, mode: Mode, pictures: bool) -> Result<Self, String> {
        Self::open(pipe, app, mode, pictures, None, Feature::Basic)
    }

    /// Only the single-window GUI with a protected overlay advertises draw.
    pub fn begin_guide(pipe: T, app: &str, pictures: bool) -> Result<Self, String> {
        Self::open(pipe, app, Mode::Guide, pictures, None, Feature::Drawing)
    }

    pub fn begin_lane(pipe: T, tag: LaneTag) -> Result<Self, String> {
        let app = tag.app().to_owned();
        Self::open(pipe, &app, Mode::Background, false, Some(tag), Feature::Basic)
    }

    fn open(
        pipe: T,
        app: &str,
        mode: Mode,
        pictures: bool,
        lane: Option<LaneTag>,
        feature: Feature,
    ) -> Result<Self, String> {
        let steering = matches!(feature, Feature::Steering | Feature::QuestionsAndSteering);
        let questions = matches!(
            feature,
            Feature::Questions | Feature::QuestionsAndSteering | Feature::Strokes
        );
        let drawing = feature == Feature::Drawing;
        let strokes = feature == Feature::Strokes;
        if !matches!(mode, Mode::Background | Mode::Guide)
            || (strokes && (!pictures || mode != Mode::Background || lane.is_some() || !stroke::canvas(app)))
            || (steering && (mode != Mode::Background || pictures || lane.is_some()))
            || (questions && (mode != Mode::Background || lane.is_some()))
            || (drawing && (mode != Mode::Guide || lane.is_some()))
            || app.trim().is_empty()
            || app.chars().count() > 256
            || app.chars().any(char::is_control)
        {
            return Err("bound app and private mode required".into());
        }
        let mut client = Self {
            pipe,
            steer: steer::State::new(steering),
            lane,
            task_id: None,
            paused_at: None,
            started: Instant::now(),
            id: 0,
            session: None,
            mode,
            pictures,
            drawing,
            strokes,
            questions: question::State::new(questions),
            source: None,
            overlay: false,
            seq: 0,
            table_seq: 0,
            size: [0, 0],
            controls: Vec::new(),
            sent: false,
            reviewing: None,
            approval: None,
            in_flight: None,
            used: HashSet::new(),
            closed: false,
        };
        let mut data = json!({
            "client": "freefall-windows/gui", "displays": [], "modes": [mode],
            "mode": mode, "platform": "windows", "capture": "app", "target_app": app,
            "input_backend": "uia", "capabilities": ["ax.elements"],
            "app_notes": false, "confirmations": true,
        });
        if steering {
            data["capabilities"] = json!(["ax.elements", "task.steer"]);
        }
        if drawing {
            data["capabilities"] = json!(["ax.elements", "draw"]);
        }
        if strokes {
            data["capabilities"] = json!(["ax.elements", "drag.path"]);
        }
        if questions {
            data["capabilities"]
                .as_array_mut()
                .unwrap()
                .push(json!("task.questions"));
        }
        if let Some(tag) = &client.lane {
            tag.attach(&mut data);
        }
        client.send(ev::SESSION_CREATE, &data)?;
        Ok(client)
    }

    fn send(&mut self, kind: &str, data: &impl Serialize) -> Result<(), String> {
        transmit(
            &mut self.pipe,
            self.session.as_deref(),
            self.started.elapsed().as_secs_f64(),
            &mut self.id,
            kind,
            data,
        )
    }

    fn table(&self) -> String {
        self.lane
            .as_ref()
            .map_or_else(|| format!("w{}", self.table_seq), |lane| lane.table(self.table_seq))
    }

    /// Publish an initial observation and a new one only when state is needed.
    /// Coordinates are in the selected window's current frame, never desktop DIPs.
    pub fn observe(&mut self, size: [u32; 2], controls: Vec<AxElement>, jpeg: Option<&[u8]>) -> Result<u32, String> {
        if self.session.is_none()
            || self.closed
            || self.questions.waiting()
            || self.reviewing.is_some()
            || self.approval.is_some()
            || self.in_flight.is_some()
            || self.pictures != jpeg.is_some()
            || jpeg.is_some_and(|b| b.is_empty() || b.len() > 3_000_000)
            || size.iter().any(|&v| !(1..=16384).contains(&v))
            || controls.len() > 150
            || controls.iter().enumerate().any(|(i, el)| {
                let role = el.role.to_ascii_lowercase();
                el.n != Some(i as u32 + 1)
                    || el.value.is_some()
                    || role.trim().is_empty()
                    || role.contains("password")
                    || role.contains("secure")
                    || el.x < 0
                    || el.y < 0
                    || el.w <= 0
                    || el.h <= 0
                    || el.x.saturating_add(el.w) > size[0] as i64
                    || el.y.saturating_add(el.h) > size[1] as i64
            })
        {
            return Err("invalid observation".into());
        }
        if self.steer.pending()
            && (!self.steer.allow_frame(self.seq) || controls.is_empty() || self.drain_progress().is_err())
        {
            self.stop();
            return Err("missing controls or queued proposal".into());
        }
        self.seq = self.seq.checked_add(1).ok_or("frame overflow")?;
        let seq = self.seq;
        if let Some(bytes) = jpeg {
            self.pipe.send_binary(media::encode(
                MediaKind::ScreenFrame,
                self.started.elapsed().as_secs_f64(),
                seq,
                bytes,
            ))?;
            self.send(
                ev::FRAME_META,
                &FrameMeta {
                    seq,
                    width: size[0],
                    height: size[1],
                    display: 0,
                    scale: 1.,
                    changed_rect: None,
                    region: Some([0., 0., size[0] as f64, size[1] as f64]),
                    windows: Some(1),
                },
            )?;
        }
        let changed =
            self.questions.blocked() || self.steer.pending() || self.size != size || self.controls != controls;
        if changed {
            self.table_seq = seq;
            self.controls = controls;
            self.size = size;
        }
        self.send(
            ev::AX_ELEMENTS,
            &AxElements {
                table: self.table(),
                frame_seq: seq,
                frame: size,
                elements: changed.then(|| self.controls.clone()),
                truncated: None,
                unchanged: (!changed).then_some(true),
            },
        )?;
        self.steer.frame_sent();
        self.questions.observed();
        Ok(seq)
    }

    pub fn task(&mut self, goal: &str) -> Result<(), String> {
        self.send_goal(goal, None)
    }

    /// A lookup can propose a short excerpt, never a filename or a URL.
    pub fn lookup(&mut self, goal: &str, nonce: &str) -> Result<(), String> {
        if self.mode != Mode::Background || self.lane.is_some() {
            return Err("single-window lookup required".into());
        }
        self.send_goal(goal, Some(source::Lookup::new(goal, nonce)?))
    }

    pub fn source_excerpt(&self) -> Option<&str> {
        self.closed.then_some(self.source.as_ref()?.excerpt.as_deref())?
    }

    fn send_goal(&mut self, goal: &str, source: Option<source::Lookup>) -> Result<(), String> {
        if self.sent || self.closed || self.seq == 0 || !(1..=1800).contains(&goal.trim().chars().count()) {
            return Err("one bounded task after observation required".into());
        }
        let mut data = json!({"text":goal});
        if let Some(item) = &source {
            data["source_request"] = json!(item.nonce);
        }
        self.source = source;
        self.sent = true;
        self.send(ev::INPUT_TEXT_APPEND, &data)
    }

    /// The parent pauses only between proposals. Never carry an approval
    /// across a pause, or resume on the old observation.
    pub fn pause(&mut self, paused: bool) -> Result<(), String> {
        if self.lane.is_none()
            || self.closed
            || !self.sent
            || self.reviewing.is_some()
            || self.in_flight.is_some()
            || self.approval.is_some()
            || paused == self.paused_at.is_some()
            || self.paused_at == Some(self.seq)
        {
            return Err("invalid pause boundary".into());
        }
        self.paused_at = paused.then_some(self.seq);
        self.send(
            ev::CLIENT_STATE,
            &json!({"pointer":{"x":0,"y":0}, "held":[], "lane_paused":paused}),
        )
    }

    pub fn confirm(&mut self, id: &str, approved: bool) -> Result<(), String> {
        let review = self.reviewing.take().ok_or("unexpected reply")?;
        if self.closed || review.confirm_id != id {
            self.closed = true;
            return Err("different approval".into());
        }
        self.approval = approved.then_some(review);
        self.closed = !approved;
        self.send(
            ev::CONFIRM_REPLY,
            &ConfirmReply {
                confirm_id: id.into(),
                approved,
            },
        )
    }

    /// A failed execution is terminal. Never reissue an ambiguous operation.
    pub fn finish(&mut self, cmd: &str, ok: bool) -> Result<(), String> {
        if self.closed || self.in_flight.take().as_deref() != Some(cmd) {
            self.closed = true;
            return Err("unexpected receipt".into());
        }
        self.closed = !ok;
        self.send(
            ev::COMMAND_RESULTS,
            &CommandResults {
                results: vec![CommandResult {
                    cmd_id: cmd.into(),
                    ok,
                    at: self.started.elapsed().as_secs_f64(),
                    error: (!ok).then(|| "target_unavailable".into()),
                    observed: (ok && self.overlay).then(|| json!({"via":"overlay"})),
                }],
            },
        )
    }

    pub fn stop(&mut self) {
        if self.session.is_some() && !self.closed {
            let cmd_ids = self.in_flight.take().into_iter().collect();
            let _ = self.send(
                ev::INPUT_NACK,
                &InputNack {
                    scope: NackScope::Escape,
                    cmd_ids,
                    released: vec![],
                },
            );
        }
        self.closed = true;
    }

    pub fn poll(&mut self, timeout: Duration) -> Result<Option<Update>, String> {
        if self.closed
            || self.in_flight.is_some()
            || self.reviewing.is_some()
            || self.paused_at.is_some()
            || self.questions.blocked()
        {
            return Err("session not ready".into());
        }
        let timeout = self.steer_timeout(timeout)?;
        let message = self.pipe.recv(timeout).inspect_err(|_| {
            if self.steer.pending() {
                self.stop();
            }
        })?;
        self.steer_timeout(Duration::ZERO)?;
        let Some(message) = message else {
            return Ok(None);
        };
        let result = self.decode(message);
        if result.is_err() {
            if self.steer.pending() {
                self.stop();
            }
            self.closed = true;
        }
        result.map(Some)
    }

    fn decode(&mut self, message: Incoming) -> Result<Update, String> {
        let Incoming::Text(text) = message else {
            return Err("unexpected end of session".into());
        };
        let env: Envelope = serde_json::from_str(&text).map_err(|_| "malformed envelope")?;
        let accepted = match &self.lane {
            Some(lane) => lane.accepts(&env),
            None => !env.lane_tagged(),
        };
        if !accepted || (self.drawing && !guide::accepts(&env)) {
            return Err("wrong lane or unsafe command".into());
        }
        let session = env.session.clone();
        if self.session.is_some() && session != self.session {
            return Err("different session".into());
        }
        let stopped_for_revision = self.steer.receive(&env, self.sent)?;
        if env.kind == ev::TASK_UPDATED {
            if let Some(pending) = &mut self.source {
                pending.track(&env.data)?;
            }
            self.questions.track(&env.data);
        }
        if env.kind == ev::TASK_QUESTION {
            if !self.sent || self.session.is_none() || self.approval.is_some() || self.steer.pending() {
                return Err("question outside a task".into());
            }
            return self.questions.receive(env.data).map(Update::Question);
        }
        let event = BrainEvent::from_checked_envelope(env)?;
        if self.lane.is_some()
            && let BrainEvent::TaskUpdated(t) = &event
        {
            if !self.sent
                || (!t.task_id.is_i64() && t.task_id.as_str().is_none_or(|s| s.trim().is_empty()))
                || self.task_id.as_ref().is_some_and(|id| id != &t.task_id)
            {
                return Err("different task".into());
            }
            self.task_id = Some(t.task_id.clone());
        }
        if self.session.is_none() {
            if let BrainEvent::SessionCreated(c) = event
                && !c.session.is_empty()
                && session.as_ref() == Some(&c.session)
            {
                self.session = Some(c.session);
                return Ok(Update::Ready);
            }
            return Err("missing session.created".into());
        }
        if stopped_for_revision {
            return Ok(Update::Progress);
        }
        match event {
            BrainEvent::Label(_) | BrainEvent::Other(_) => Ok(Update::Progress),
            BrainEvent::TaskUpdated(t) if t.state == "active" => Ok(Update::Progress),
            BrainEvent::TaskUpdated(t) if self.sent && t.state == "done" && self.approval.is_none() => {
                self.closed = true;
                Ok(Update::Done)
            }
            BrainEvent::Say(s) if self.sent => Ok(Update::Say(s.text)),
            // Never relay provider/transport text into a trusted native status.
            // Only these local failure reasons get a specific explanation.
            BrainEvent::Error(e) if self.sent => Err(match e.code.as_str() {
                "search_scope" => "search_scope",
                "read_only" => "read_only",
                "duplicate_destination" => "duplicate_destination",
                "missing_effect" => "missing_effect",
                "source_missing" => "source_missing",
                "question_timeout" | "question_no_frame" => "question_timeout",
                "question_cancelled" => "question_cancelled",
                _ => "session failed",
            }
            .into()),
            BrainEvent::ConfirmRequest(r) if self.sent && self.mode == Mode::Background => {
                if self.approval.is_some()
                    || r.confirm_id.is_empty()
                    || !self.used.insert(format!("r:{}", r.confirm_id))
                    || r.cmd_id
                        .as_ref()
                        .is_none_or(|id| id.is_empty() || self.used.contains(id))
                    || r.operation.as_deref().is_none_or(str::is_empty)
                    || r.summary.trim().is_empty()
                    || !(0.0..=60.).contains(&r.countdown_s)
                    || r.countdown_s == 0.
                {
                    return Err("unbound confirmation".into());
                }
                let line = self.operation(r.operation.as_deref().unwrap_or_default())?;
                if !line.posts_input()
                    || !self.permitted(&line)
                    || line.is_element() != r.element_table.is_some()
                    || r.element_table.as_ref().is_some_and(|t| t != &self.table())
                {
                    return Err("unsupported confirmation".into());
                }
                self.reviewing = Some(r.clone());
                Ok(Update::Review(r))
            }
            BrainEvent::Commands(mut c) if self.sent && c.cmds.len() == 1 => self.command(c.cmds.remove(0)),
            _ => Err("unexpected session event".into()),
        }
    }

    fn permitted(&self, line: &Line) -> bool {
        if !self.steer.permitted(line, &self.controls) {
            return false;
        }
        if self.lane.is_some() {
            return match line {
                Line::NoInput { verb } => matches!(verb.as_str(), "done" | "say" | "note" | "point"),
                Line::Wait { .. } | Line::PressElement { .. } | Line::TypeElement { .. } => true,
                _ => false,
            };
        }
        match line {
            Line::NoInput { .. } | Line::Wait { .. } => true,
            Line::TypeElement { .. } | Line::PressElement { .. } => self.mode == Mode::Background,
            Line::Stroke { .. } => self.strokes && self.mode == Mode::Background && self.pictures,
            Line::Click {
                button: Button::Left,
                count: 1,
                ..
            }
            | Line::Drag { .. }
            | Line::Scroll { dx: 0, .. } => self.mode == Mode::Background && self.pictures,
            _ => false,
        }
    }

    fn command(&mut self, command: WireCommand) -> Result<Update, String> {
        let draw = self.drawing.then(|| Guide::parse(&command.line)).flatten();
        let line = if draw.is_some() {
            Line::NoInput { verb: "draw".into() }
        } else {
            self.operation(&command.line)?
        };
        let seq = command.frame_seq.ok_or("missing frame")?;
        if command.mode != Some(self.mode)
            || command.cmd_id.is_empty()
            || self.used.len() > 512
            || !self.used.insert(command.cmd_id.clone())
            || !self.permitted(&line)
            || command.seq != Some(seq)
            || seq == 0
            || seq > self.seq
            || seq < self.steer.floor
            || (line.posts_input() && seq < self.table_seq)
        {
            return Err("stale or unsupported command".into());
        }
        let number = match &line {
            Line::PressElement { n } | Line::TypeElement { n, .. } => Some(*n),
            Line::NoInput { verb } if verb == "point" => command
                .line
                .split_whitespace()
                .nth(1)
                .and_then(|s| s.strip_prefix('#'))
                .and_then(|s| s.parse().ok()),
            _ => draw.as_ref().and_then(Guide::anchor),
        };
        let point = matches!(&line, Line::NoInput { verb } if verb == "point");
        if self.drawing
            && (draw.is_some() || point)
            && (seq != self.seq
                || self.approval.is_some()
                || !guide::valid_target(&command, number, &self.controls, self.pictures, self.size, point))
        {
            return Err("unbound guide command".into());
        }
        if self.lane.is_some()
            && (command.target.is_some()
                || (matches!(&line, Line::NoInput { verb } if verb == "point") && number.is_none())
                || !matches!(
                    command.line.split_whitespace().next(),
                    Some("press" | "type" | "point" | "wait" | "done" | "say" | "note")
                ))
        {
            return Err("not a lane command".into());
        }
        match (number, &command.element) {
            (Some(n), Some(reference))
                if n > 0
                    && (n as usize) <= self.controls.len()
                    && reference.n == n
                    && reference.table == self.table()
                    && seq >= self.table_seq
                    && self.controls[n as usize - 1].enabled != Some(false) => {}
            (None, None) => {}
            _ => return Err("element reference changed".into()),
        }
        let approved = if let Some(a) = self.approval.take() {
            if a.cmd_id.as_ref() != Some(&command.cmd_id)
                || a.operation.as_ref() != Some(&command.line)
                || a.element_table.as_ref() != command.element.as_ref().map(|el| &el.table)
            {
                return Err("confirmation no longer matches".into());
            }
            true
        } else {
            false
        };
        let inside = |x, y| (0..self.size[0] as i64).contains(&x) && (0..self.size[1] as i64).contains(&y);
        if let Some((x, y)) = line.point()
            && (seq != self.seq
                || !inside(x, y)
                || matches!(line, Line::Drag { x2, y2, .. } if !inside(x2, y2))
                || (matches!(line, Line::Click { .. } | Line::Drag { .. } | Line::Stroke { .. }) && !approved))
        {
            return Err("unapproved or stale visual action".into());
        }
        self.steer.claim(&line, approved, seq == self.seq)?;
        self.overlay = self.drawing && (draw.is_some() || point);
        self.in_flight = Some(command.cmd_id.clone());
        Ok(Update::Execute {
            command,
            line,
            approved,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::transport::{MemTransport, mem_pair};
    use serde_json::Value;

    fn event(t: &mut MemTransport, kind: &str, data: Value) {
        t.send_text(encode(kind, Some("s"), 0.5, 1, &data)).unwrap();
    }

    fn read(t: &mut MemTransport) -> Envelope {
        let Some(Incoming::Text(text)) = t.recv(Duration::ZERO).unwrap() else {
            panic!()
        };
        serde_json::from_str(&text).unwrap()
    }

    fn element(name: &str) -> AxElement {
        AxElement {
            n: Some(1),
            role: "button".into(),
            title: Some(name.into()),
            x: 4,
            y: 8,
            w: 20,
            h: 12,
            ..Default::default()
        }
    }

    fn start(mode: Mode, pictures: bool) -> (WindowClient<MemTransport>, MemTransport) {
        let (a, mut b) = mem_pair();
        let mut client = WindowClient::begin(a, "Fixture", mode, pictures).unwrap();
        let create = read(&mut b);
        assert_eq!(create.data["capture"], "app");
        assert_eq!(create.data["modes"], json!([mode]));
        assert_eq!(create.data["capabilities"], json!(["ax.elements"]));
        assert_eq!(create.data["target_app"], "Fixture");
        assert!(client.task("no frame yet").is_err());
        event(&mut b, ev::SESSION_CREATED, json!({"session":"s","brain":"fixture"}));
        assert_eq!(client.poll(Duration::ZERO).unwrap(), Some(Update::Ready));
        client
            .observe([120, 80], vec![element("Delete")], pictures.then_some(&[1, 2, 3]))
            .unwrap();
        if pictures {
            let Some(Incoming::Binary(bytes)) = b.recv(Duration::ZERO).unwrap() else {
                panic!()
            };
            let (kind, _, n, data) = media::decode(&bytes).unwrap();
            assert_eq!((kind, n, data), (MediaKind::ScreenFrame, 1, &[1u8, 2, 3][..]));
            assert_eq!(read(&mut b).kind, ev::FRAME_META);
        }
        let table = read(&mut b);
        assert_eq!(table.data["table"], "w1");
        assert!(table.data["elements"][0].get("value").is_none());
        client.task("test").unwrap();
        assert!(client.task("another").is_err());
        assert_eq!(read(&mut b).kind, ev::INPUT_TEXT_APPEND);
        (client, b)
    }

    #[test]
    fn a_question_is_not_a_review_and_the_next_control_table_must_be_fresh() {
        for steer in [false, true] {
            let (a, mut b) = mem_pair();
            let mut c = WindowClient::begin_interactive(a, "Fixture", false, steer).unwrap();
            let create = read(&mut b);
            assert!(
                create.data["capabilities"]
                    .as_array()
                    .unwrap()
                    .contains(&json!("task.questions"))
            );
            event(
                &mut b,
                ev::SESSION_CREATED,
                json!({"session":"s","brain":"fixture","task_steering":steer}),
            );
            assert_eq!(c.poll(Duration::ZERO).unwrap(), Some(Update::Ready));
            c.observe([120, 80], vec![element("Search")], None).unwrap();
            assert_eq!(read(&mut b).data["table"], "w1");
            c.task("one user task").unwrap();
            assert_eq!(read(&mut b).kind, ev::INPUT_TEXT_APPEND);
            event(
                &mut b,
                ev::TASK_UPDATED,
                json!({"task_id":"1","state":"active","title":"one user task","origin":"user"}),
            );
            assert_eq!(c.poll(Duration::ZERO).unwrap(), Some(Update::Progress));
            let data = json!({"task_id":"1","question_id":"a".repeat(32),"prompt":"Which file?","timeout_s":180});
            event(&mut b, ev::TASK_QUESTION, data.clone());
            let Some(Update::Question(q)) = c.poll(Duration::ZERO).unwrap() else {
                panic!()
            };
            assert!(!c.can_steer());
            assert!(c.confirm(&"a".repeat(32), true).is_err());
            assert!(c.task("second").is_err());
            assert!(c.observe([120, 80], vec![element("Search")], None).is_err());
            for answer in ["", "  ", "a\nb", "a\u{202e}b", &"a".repeat(1001)] {
                assert!(c.answer(&q, answer).is_err());
            }
            c.answer(&q, "  notes  ").unwrap();
            assert!(c.answer(&q, "again").is_err());
            let answer = read(&mut b);
            assert_eq!(answer.kind, ev::TASK_ANSWER);
            assert_eq!(
                answer.data,
                json!({"task_id":"1","question_id":"a".repeat(32),"answer":"notes"})
            );
            assert!(c.poll(Duration::ZERO).is_err());
            c.observe([120, 80], vec![element("Search")], None).unwrap();
            assert_eq!(read(&mut b).data["table"], "w2");
            event(&mut b, ev::TASK_QUESTION, data);
            assert!(c.poll(Duration::ZERO).is_err());
        }
    }

    #[test]
    fn only_negotiated_questions_for_the_current_task_are_accepted() {
        let (mut c, mut b) = start(Mode::Background, false);
        let data = json!({"task_id":"1","question_id":"a".repeat(32),"prompt":"Which file?","timeout_s":180});
        event(&mut b, ev::TASK_QUESTION, data.clone());
        assert!(c.poll(Duration::ZERO).is_err());
        let mut state = question::State::new(true);
        assert!(state.receive(data.clone()).is_err());
        state.track(&json!({"task_id":1,"state":"active","origin":"model"}));
        assert!(state.receive(data.clone()).is_err());
        state.track(&json!({"task_id":2,"state":"active","origin":"user"}));
        assert!(state.receive(data.clone()).is_err());
        state.track(&json!({"task_id":1,"state":"active","origin":"user"}));
        for (key, value) in [
            ("question_id", json!("x")),
            ("timeout_s", json!(181)),
            ("prompt", json!("")),
            ("approved", json!(true)),
            ("prompt", json!("a\u{202e}b")),
        ] {
            let mut bad = data.clone();
            bad[key] = value;
            assert!(state.receive(bad).is_err());
        }
        assert!(state.receive(data).is_ok());
    }

    #[test]
    fn report_only_recognized_user_constraints_and_end_the_session() {
        for code in [
            "search_scope",
            "read_only",
            "duplicate_destination",
            "missing_effect",
            "private unknown code",
        ] {
            let (mut client, mut pipe) = start(Mode::Background, false);
            event(
                &mut pipe,
                ev::ERROR,
                json!({"code":code,"message":"untrusted review data"}),
            );
            let reason = client.poll(Duration::ZERO).unwrap_err();
            assert_eq!(reason, if code.contains(' ') { "session failed" } else { code });
            assert!(client.closed && client.poll(Duration::ZERO).is_err());
        }
    }

    const GROUP: &str = "11e83090-759b-4701-b334-ea3a40c12345";

    fn tags(mut data: Value) -> Value {
        data["lane_id"] = json!("2");
        data["lane_label"] = json!("Fixture");
        data["lane_color"] = json!("#047568");
        data
    }

    fn lane_session() -> (WindowClient<MemTransport>, MemTransport) {
        let (a, mut t) = mem_pair();
        let tag = LaneTag::new(2, "Fixture", GROUP, "123-789-111").unwrap();
        let mut c = WindowClient::begin_lane(a, tag).unwrap();
        let first = read(&mut t);
        assert_eq!(first.data["lane_window"], "123-789-111");
        assert_eq!(first.data["lane_group"], GROUP);
        assert_eq!(first.data["lane_label"], "Fixture");
        assert_eq!(first.data["lane_id"], "2");
        assert_eq!(first.data["lane_color"], "#047568");
        assert_eq!(first.data["capabilities"], json!(["ax.elements"]));
        assert_eq!(first.data["modes"], json!(["background"]));
        assert_eq!(first.data["confirmations"], true);
        event(&mut t, ev::SESSION_CREATED, tags(json!({"session":"s","brain":"test"})));
        assert_eq!(c.poll(Duration::ZERO).unwrap(), Some(Update::Ready));
        assert!(c.observe([120, 80], vec![element("Test")], Some(&[0])).is_err());
        c.observe([120, 80], vec![element("Test")], None).unwrap();
        assert_eq!(read(&mut t).data["table"], "l2w1");
        c.task("search").unwrap();
        assert_eq!(read(&mut t).kind, ev::INPUT_TEXT_APPEND);
        (c, t)
    }

    fn lane_command() -> Value {
        let mut el = cmd();
        el["element"]["table"] = json!("l2w1");
        el["ax_only"] = json!(true);
        tags(json!({"cmds":[el]}))
    }

    #[test]
    fn caller_cannot_widen_lane_or_spoof_labels() {
        for (n, app, group, window) in [
            (4, "Fixture", GROUP, "1"),
            (1, "Fixture\nFake", GROUP, "1"),
            (3, "Fixture", "other", "1"),
            (2, "Fixture", GROUP, "A title"),
            (2, "Fixture", GROUP, "../1"),
        ] {
            assert!(LaneTag::new(n, app, group, window).is_err());
        }
        let (a, mut t) = mem_pair();
        let mut c = WindowClient::begin_lane(a, LaneTag::new(2, "Fixture", GROUP, "1").unwrap()).unwrap();
        event(&mut t, ev::SESSION_CREATED, json!({"session":"s","brain":"old"}));
        assert!(c.poll(Duration::ZERO).is_err());
        let (mut c, mut t) = start(Mode::Background, false);
        event(&mut t, ev::COMMANDS, lane_command());
        assert!(c.poll(Duration::ZERO).is_err());
        assert!(BrainEvent::parse(&encode(ev::COMMANDS, Some("s"), 0., 1, &lane_command())).is_err());
    }

    #[test]
    fn lane_commands_require_tags_scope_and_an_exact_control() {
        for (key, value) in [
            ("target", json!({"x":1,"y":2})),
            ("image", json!({})),
            ("ax_only", json!(false)),
            ("mode", json!("drive")),
            ("lane_id", json!("2")),
            ("line", json!("click 1 1")),
            ("line", json!("press ctrl+c")),
            ("line", json!("point 5 10")),
            ("element", json!({"table":"l3w1","n":1})),
        ] {
            let (mut c, mut t) = lane_session();
            let mut data = lane_command();
            data["cmds"][0][key] = value;
            event(&mut t, ev::COMMANDS, data);
            assert!(c.poll(Duration::ZERO).is_err(), "{key}");
        }
        for (key, val) in [
            ("lane_id", json!("1")),
            ("lane_id", json!(2)),
            ("lane_label", json!("Other")),
            ("lane_color", json!("#245AD3")),
            ("lane_window", json!("other")),
        ] {
            let (mut c, mut t) = lane_session();
            let mut data = lane_command();
            data[key] = val;
            event(&mut t, ev::COMMANDS, data);
            assert!(c.poll(Duration::ZERO).is_err(), "{key}");
        }
    }

    #[test]
    fn pause_requires_new_observation_and_never_reuses_approval() {
        let (mut c, mut t) = lane_session();
        c.pause(true).unwrap();
        assert_eq!(
            read(&mut t).data,
            json!({"held":[],"pointer":{"x":0,"y":0},"lane_paused":true})
        );
        assert!(c.pause(false).is_err());
        assert!(c.poll(Duration::ZERO).is_err());
        c.observe([120, 80], vec![element("Test")], None).unwrap();
        assert_eq!(read(&mut t).data["unchanged"], true);
        c.pause(false).unwrap();
        assert_eq!(read(&mut t).data["lane_paused"], false);
        event(
            &mut t,
            ev::CONFIRM_REQUEST,
            tags(json!({"cmd_id":"c","confirm_id":"r","operation":"press #1",
            "element_table":"l2w1","summary":"Test","countdown_s":60})),
        );
        assert!(matches!(c.poll(Duration::ZERO).unwrap(), Some(Update::Review(_))));
        assert!(c.pause(true).is_err());
        c.confirm("r", true).unwrap();
        assert!(c.pause(true).is_err());
        assert_eq!(read(&mut t).data["confirm_id"], "r");
        event(&mut t, ev::COMMANDS, lane_command());
        assert!(matches!(
            c.poll(Duration::ZERO).unwrap(),
            Some(Update::Execute { approved: true, .. })
        ));
        assert!(c.pause(true).is_err());
        c.finish("c", true).unwrap();
        event(&mut t, ev::COMMANDS, lane_command());
        assert!(c.poll(Duration::ZERO).is_err());
    }

    #[test]
    fn same_pipe_cannot_change_task_or_offer_another_lanes_review() {
        let (mut c, mut t) = lane_session();
        event(
            &mut t,
            ev::TASK_UPDATED,
            tags(json!({"title":"search","task_id":1,"state":"active"})),
        );
        assert_eq!(c.poll(Duration::ZERO).unwrap(), Some(Update::Progress));
        event(
            &mut t,
            ev::TASK_UPDATED,
            tags(json!({"title":"search","task_id":2,"state":"done"})),
        );
        assert!(c.poll(Duration::ZERO).is_err());
        let (mut c, mut t) = lane_session();
        event(
            &mut t,
            ev::CONFIRM_REQUEST,
            tags(json!({"cmd_id":"c","confirm_id":"r","operation":"press #1",
            "element_table":"l1w1","summary":"Test","countdown_s":60})),
        );
        assert!(c.poll(Duration::ZERO).is_err());
    }

    fn cmd() -> Value {
        json!({"cmd_id":"c","line":"press #1","seq":1,"frame_seq":1,"mode":"background",
              "element":{"n":1,"table":"w1"}})
    }

    fn approve(c: &mut WindowClient<MemTransport>, t: &mut MemTransport, yes: bool) {
        event(
            t,
            ev::CONFIRM_REQUEST,
            json!({"cmd_id":"c","confirm_id":"r","operation":"press #1",
            "element_table":"w1","summary":"Delete","countdown_s":60}),
        );
        assert!(matches!(c.poll(Duration::ZERO).unwrap(), Some(Update::Review(_))));
        c.confirm("r", yes).unwrap();
        assert_eq!(read(t).data["approved"], yes);
    }

    #[test]
    fn one_approved_complete_path_only_on_a_selected_visual_canvas() {
        type Client = WindowClient<MemTransport>;
        assert!(Client::painting_request("mspaint.exe", "在当前画布画一棵树"));
        assert!(!Client::painting_request("browser.exe", "draw a tree"));
        assert!(!Client::painting_request("photoshop.exe", "不要画一个圆"));
        let (not_paint, _) = mem_pair();
        assert!(Client::begin_painting(not_paint, "browser.exe").is_err());
        let path = "drag 10 20 30 40 75 50 10 20";
        for permit in [false, true] {
            let (pipe, mut t) = mem_pair();
            let mut c = Client::begin_painting(pipe, "mspaint.exe").unwrap();
            assert_eq!(
                read(&mut t).data["capabilities"],
                json!(["ax.elements", "drag.path", "task.questions"])
            );
            event(&mut t, ev::SESSION_CREATED, json!({"session":"s","brain":"fixture"}));
            assert_eq!(c.poll(Duration::ZERO).unwrap(), Some(Update::Ready));
            c.observe([120, 80], vec![], Some(&[1, 2, 3])).unwrap();
            assert!(matches!(t.recv(Duration::ZERO).unwrap(), Some(Incoming::Binary(_))));
            assert_eq!(read(&mut t).kind, ev::FRAME_META);
            assert_eq!(read(&mut t).kind, ev::AX_ELEMENTS);
            c.task("draw a tree").unwrap();
            read(&mut t);
            for wrong in [
                "drag 10 20 30 40 25",
                "drag 10 10 10 10 10 10",
                "drag 1 2 55 81 1 2",
                "drag 10 10 20 20 10 10 click 1 1",
                &format!("drag {}", "1 1 ".repeat(201)),
            ] {
                assert!(c.operation(wrong).is_err(), "{wrong}");
            }
            if permit {
                event(
                    &mut t,
                    ev::CONFIRM_REQUEST,
                    json!({"cmd_id":"c","confirm_id":"r","operation":path,
                    "summary":"one stroke","countdown_s":60}),
                );
                assert!(matches!(c.poll(Duration::ZERO).unwrap(), Some(Update::Review(_))));
                c.confirm("r", true).unwrap();
                assert_eq!(read(&mut t).data["approved"], true);
            }
            event(
                &mut t,
                ev::COMMANDS,
                json!({"cmds":[{"cmd_id":"c","line":path,"seq":1,"frame_seq":1,"mode":"background"}]}),
            );
            if permit {
                let Some(Update::Execute {
                    line: Line::Stroke { points },
                    approved: true,
                    ..
                }) = c.poll(Duration::ZERO).unwrap()
                else {
                    panic!()
                };
                assert_eq!(points, vec![[10, 20], [30, 40], [75, 50], [10, 20]]);
            } else {
                assert!(c.poll(Duration::ZERO).is_err());
            }
        }
    }

    #[test]
    fn one_permit_and_one_receipt_only() {
        let (mut c, mut t) = start(Mode::Background, false);
        approve(&mut c, &mut t, true);
        event(&mut t, ev::COMMANDS, json!({"cmds":[cmd()]}));
        assert!(matches!(
            c.poll(Duration::ZERO).unwrap(),
            Some(Update::Execute { approved: true, .. })
        ));
        c.finish("c", true).unwrap();
        assert_eq!(read(&mut t).data["results"][0]["ok"], true);
        event(&mut t, ev::COMMANDS, json!({"cmds":[cmd()]}));
        assert!(c.poll(Duration::ZERO).is_err());
        assert!(c.finish("c", true).is_err());
    }

    #[test]
    fn reject_mismatched_approvals_modes_and_frames() {
        for (k, v) in [
            ("cmd_id", json!("else")),
            ("line", json!("type #1 \"replaced\"")),
            ("element", json!({"n":1,"table":"different"})),
            ("element", json!({"n":2,"table":"w1"})),
            ("frame_seq", json!(2)),
            ("mode", json!("drive")),
            ("seq", json!(0)),
        ] {
            let (mut c, mut t) = start(Mode::Background, false);
            approve(&mut c, &mut t, true);
            let mut command = cmd();
            command[k] = v;
            event(&mut t, ev::COMMANDS, json!({"cmds":[command]}));
            assert!(c.poll(Duration::ZERO).is_err());
        }
        let (mut c, mut t) = start(Mode::Background, false);
        approve(&mut c, &mut t, false);
        event(&mut t, ev::COMMANDS, json!({"cmds":[cmd()]}));
        assert!(c.poll(Duration::ZERO).is_err());
    }

    #[test]
    fn refuse_extra_pixels_controls_and_unauthorized_operations() {
        let (mut c, mut t) = start(Mode::Background, false);
        assert!(c.observe([120, 80], vec![], Some(&[1])).is_err());
        for el in [
            AxElement {
                value: Some("private".into()),
                ..element("a")
            },
            AxElement {
                role: "SecureEdit".into(),
                ..element("a")
            },
            AxElement {
                w: i64::MAX,
                ..element("a")
            },
        ] {
            assert!(c.observe([120, 80], vec![el], None).is_err());
        }
        assert_eq!(c.observe([120, 80], vec![element("Delete")], None), Ok(2));
        let data = read(&mut t).data;
        assert_eq!(data["unchanged"], true);
        assert_eq!(data["frame_seq"], 2);
        assert!(data.get("elements").is_none());
        assert_eq!(c.observe([120, 80], vec![element("Search")], None), Ok(3));
        assert_eq!(read(&mut t).data["table"], "w3");
        event(&mut t, ev::COMMANDS, json!({"cmds":[cmd()]}));
        assert!(c.poll(Duration::ZERO).is_err());

        for s in [
            "type \"injection\"",
            "press ctrl+v",
            "open Browser",
            "click 10 10",
            "drag 1 1 12 10",
            "scroll 10 81 0 1",
            "press enter",
            "hold mouse_left",
        ] {
            let (mut c, mut t) = start(Mode::Background, true);
            let mut command = cmd();
            command["line"] = json!(s);
            command["element"] = Value::Null;
            event(&mut t, ev::COMMANDS, json!({"cmds":[command]}));
            assert!(c.poll(Duration::ZERO).is_err(), "{s}");
        }
    }

    #[test]
    fn guide_cannot_post_and_stop_will_not_wait_for_server() {
        let (mut c, mut t) = start(Mode::Guide, false);
        let mut command = cmd();
        command["mode"] = json!("guide");
        event(&mut t, ev::COMMANDS, json!({"cmds":[command]}));
        assert!(c.poll(Duration::ZERO).is_err());
        let (mut c, mut t) = start(Mode::Background, false);
        c.stop();
        c.stop();
        assert_eq!(read(&mut t).kind, ev::INPUT_NACK);
        assert!(t.recv(Duration::ZERO).unwrap().is_none());
        assert!(c.poll(Duration::ZERO).is_err());
    }

    #[test]
    fn refuse_unexpected_session_or_batch() {
        let (mut c, mut t) = start(Mode::Background, false);
        t.send_text(encode(ev::COMMANDS, Some("old"), 0., 1, &json!({"cmds":[cmd()]})))
            .unwrap();
        assert!(c.poll(Duration::ZERO).is_err());
        let (mut c, mut t) = start(Mode::Background, false);
        event(&mut t, ev::COMMANDS, json!({"cmds":[cmd(),cmd()]}));
        assert!(c.poll(Duration::ZERO).is_err());
    }
}
