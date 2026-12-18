//! In-place corrections are optional and strictly pre-action. Both halves of
//! the hand-off must bind to this connection, a live task and one fresh nonce.
use super::*;
use serde_json::Value;

const LIMIT: Duration = Duration::from_secs(75);

#[derive(PartialEq)]
enum Phase {
    Stopping,
    Editing,
    Observed,
    Starting,
}

struct Revision {
    id: String,
    phase: Phase,
    start: Instant,
    previous: u32,
}

#[derive(Default)]
pub(super) struct State {
    offered: bool,
    enabled: bool,
    blocked: bool,
    written: bool,
    task: Option<String>,
    revision: Option<Revision>,
    seen_tasks: HashSet<String>,
    seen_revisions: HashSet<String>,
    pub(super) floor: u32,
}

fn uuid(id: &str) -> bool {
    id.len() == 36
        && id.bytes().enumerate().all(|(i, c)| match i {
            8 | 13 | 18 | 23 => c == b'-',
            14 => c == b'4',
            19 => matches!(c, b'8' | b'9' | b'a' | b'b'),
            _ => c.is_ascii_digit() || (b'a'..=b'f').contains(&c),
        })
}

fn task_id(value: &Value) -> Result<String, String> {
    if value.is_i64() || value.is_u64() {
        return Ok(value.to_string());
    }
    value
        .as_str()
        .filter(|s| !s.is_empty() && s.len() <= 128 && !s.chars().any(|c| c.is_control() || c.is_whitespace()))
        .map(str::to_owned)
        .ok_or_else(|| "invalid task identity".into())
}

fn progress(kind: &str) -> bool {
    matches!(kind, ev::LABEL_UPDATED | ev::CLOCK_REPORT)
}

impl State {
    pub(super) fn new(offered: bool) -> Self {
        Self {
            offered,
            ..Self::default()
        }
    }

    pub(super) fn permitted(&self, line: &Line, controls: &[AxElement]) -> bool {
        if self.floor == 0 || !line.posts_input() {
            return true;
        }
        let Line::TypeElement { n, text } = line else {
            return false;
        };
        !self.written
            && *n > 0
            && controls
                .get(*n as usize - 1)
                .is_some_and(|el| el.role == "field" && el.enabled != Some(false))
            && !text.trim().is_empty()
            && text.chars().count() <= 512
            && !text.chars().any(char::is_control)
    }

    pub(super) fn claim(&mut self, line: &Line, approved: bool, current: bool) -> Result<(), String> {
        if self.floor > 0 && line.posts_input() {
            if !approved || !current || self.written || !matches!(line, Line::TypeElement { .. }) {
                return Err("unapproved or repeated revised input".into());
            }
            self.written = true;
        }
        Ok(())
    }

    pub(super) fn pending(&self) -> bool {
        self.revision.is_some()
    }

    pub(super) fn allow_frame(&self, seq: u32) -> bool {
        self.revision
            .as_ref()
            .is_none_or(|r| r.phase == Phase::Editing && seq == r.previous && r.start.elapsed() < LIMIT)
    }

    pub(super) fn frame_sent(&mut self) {
        if let Some(r) = &mut self.revision {
            r.phase = Phase::Observed;
        }
    }

    // Returns true only for the stop acknowledgement of our own correction.
    pub(super) fn receive(&mut self, env: &Envelope, sent: bool) -> Result<bool, String> {
        let data = &env.data;
        let kind = env.kind.as_str();
        let tagged = data.get("revision_id").is_some();
        if data.get("revision_task").is_some() || (tagged && (!self.pending() || kind != ev::TASK_UPDATED)) {
            return Err("unexpected revision".into());
        }
        if kind == ev::SESSION_CREATED && !sent {
            self.enabled = self.offered && data["task_steering"] == true;
            return Ok(false);
        }
        if !self.enabled || progress(kind) {
            return Ok(false);
        }
        if let Some(r) = &mut self.revision {
            if kind != ev::TASK_UPDATED || data["revision_id"].as_str() != Some(&r.id) {
                return Err("unbound revision".into());
            }
            let task = task_id(&data["task_id"])?;
            match r.phase {
                Phase::Stopping if data["state"] == "stopped" && self.task.as_ref() == Some(&task) => {
                    r.phase = Phase::Editing;
                    return Ok(true);
                }
                Phase::Starting
                    if data["state"] == "active"
                        && data["origin"] == "user"
                        && self.seen_tasks.insert(task.clone()) =>
                {
                    self.task = Some(task);
                    self.floor = r.previous + 1;
                    self.revision = None;
                    return Ok(false);
                }
                _ => return Err("unsafe revision transition".into()),
            }
        }
        if kind == ev::TASK_UPDATED {
            let task = task_id(&data["task_id"])?;
            if !sent || self.task.as_ref().is_some_and(|id| id != &task) {
                return Err("changed active task".into());
            }
            if data["state"] == "active" && data["origin"] == "user" {
                // The session supports corrections, but a particular request
                // (e.g. a compound workflow) may not. Never restore a veto.
                if data.get("task_steering").is_some_and(|v| v != true) {
                    self.blocked = true;
                }
                self.seen_tasks.insert(task.clone());
                self.task = Some(task);
                return Ok(false);
            }
        }
        // No corrections after a command, safety event, confirmation or an
        // ambiguous origin. Completion cannot re-open a previously used gate.
        self.blocked = true;
        if matches!(kind, ev::COMMANDS | ev::CONFIRM_REQUEST) {
            if let Some(id) = data.get("task_id")
                && Some(task_id(id)?) != self.task
            {
                return Err("different command task".into());
            }
            if self.floor > 0 && data.get("target").is_some() {
                return Err("unexpected target".into());
            }
            for cmd in data["cmds"].as_array().into_iter().flatten() {
                if self.floor > 0
                    && (cmd.get("target").is_some()
                        || (cmd.get("element").is_some_and(|el| !el.is_null()) && cmd["ax_only"] != true))
                {
                    return Err("expected UIA-only command".into());
                }
                if cmd.get("revision_id").is_some()
                    || cmd.get("revision_task").is_some()
                    || (cmd.get("task_id").is_some() && Some(task_id(&cmd["task_id"])?) != self.task)
                {
                    return Err("stale command binding".into());
                }
            }
        }
        Ok(false)
    }
}

impl<T: Transport> WindowClient<T> {
    /// Restricted to a single manually selected, reviewed UIA task.
    pub fn begin_steering(pipe: T, app: &str) -> Result<Self, String> {
        Self::open(pipe, app, Mode::Background, false, None, super::Feature::Steering)
    }

    pub fn can_steer(&self) -> bool {
        self.steer.enabled
            && !self.steer.blocked
            && !self.steer.pending()
            && self.steer.task.is_some()
            && !self.controls.is_empty()
            && !self.closed
            && self.sent
            && self.lane.is_none()
            && self.mode == Mode::Background
            && !self.pictures
            && self.in_flight.is_none()
            && self.reviewing.is_none()
            && self.approval.is_none()
            && self.paused_at.is_none()
    }

    pub fn steering_ready(&self) -> bool {
        !self.closed
            && self
                .steer
                .revision
                .as_ref()
                .is_some_and(|r| r.phase == Phase::Editing && r.start.elapsed() < LIMIT)
    }

    pub(super) fn steer_timeout(&mut self, timeout: Duration) -> Result<Duration, String> {
        let Some(r) = &self.steer.revision else {
            return Ok(timeout);
        };
        let left = LIMIT.saturating_sub(r.start.elapsed());
        if left.is_zero() {
            self.stop();
            return Err("revision expired".into());
        }
        Ok(timeout.min(left))
    }

    pub(super) fn drain_progress(&mut self) -> Result<(), String> {
        // Refuse queued proposals even if the GUI has not rendered them yet.
        for _ in 0..16 {
            let Some(msg) = self.pipe.recv(Duration::ZERO)? else {
                return Ok(());
            };
            let Incoming::Text(ref text) = msg else {
                return Err("connection lost".into());
            };
            let env: Envelope = serde_json::from_str(text).map_err(|_| "malformed envelope")?;
            if !progress(&env.kind) || self.decode(msg)? != Update::Progress {
                return Err("proposal already queued".into());
            }
        }
        Err("busy session".into())
    }

    /// Freeze proposals immediately. A failed attempt closes this client.
    pub fn request_steering(&mut self, id: &str) -> Result<(), String> {
        if !self.can_steer()
            || !uuid(id)
            || !self.steer.seen_revisions.insert(id.into())
            || self.drain_progress().is_err()
        {
            self.stop();
            return Err("unsafe correction".into());
        }
        self.steer.revision = Some(Revision {
            id: id.into(),
            phase: Phase::Stopping,
            start: Instant::now(),
            previous: self.seq,
        });
        let payload =
            json!({"scope":"escape","cmd_ids":[],"released":[],"revision_id":id,"revision_task":self.steer.task});
        self.send(ev::INPUT_NACK, &payload).inspect_err(|_| self.stop())
    }

    /// A new, complete observation must have been published after the echo.
    /// Only the confirmed amendment crosses the wire. Never resend the goal.
    pub fn revise(&mut self, delta: &str) -> Result<(), String> {
        let valid = !self.closed && !delta.trim().is_empty() && delta.chars().count() <= 1800
            && !delta.chars().any(|c| c.is_control() || matches!(c, '\u{200b}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{feff}'))
            && self.steer.revision.as_ref().is_some_and(|r| r.phase == Phase::Observed && self.seq > r.previous && self.table_seq == self.seq);
        if !valid || self.drain_progress().is_err() {
            self.stop();
            return Err("missing fresh observation or amendment".into());
        }
        self.steer_timeout(Duration::ZERO)?;
        let r = self.steer.revision.as_mut().ok_or("missing revision")?;
        r.phase = Phase::Starting;
        let payload = json!({"text":delta,"revision_id":r.id});
        self.send(ev::INPUT_TEXT_APPEND, &payload).inspect_err(|_| self.stop())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::transport::{MemTransport, mem_pair};
    const ID: &str = "11e83090-759b-4701-b334-ea3a40c12345";
    const NEXT: &str = "a1000000-1111-4222-8333-ea3a40c12345";
    type Test = WindowClient<MemTransport>;

    fn send(t: &mut MemTransport, kind: &str, data: Value) {
        t.send_text(encode(kind, Some("s"), 0.0, 1, &data)).unwrap();
    }

    fn read(t: &mut MemTransport, kind: &str) -> Value {
        let Some(Incoming::Text(text)) = t.recv(Duration::ZERO).unwrap() else {
            panic!("expected text")
        };
        let env: Envelope = serde_json::from_str(&text).unwrap();
        assert_eq!(env.kind, kind);
        if kind != ev::SESSION_CREATE {
            assert_eq!(env.session.as_deref(), Some("s"));
        }
        env.data
    }

    fn frame(c: &mut Test, t: &mut MemTransport, n: u32) {
        let controls = vec![AxElement {
            n: Some(1),
            role: "field".into(),
            title: Some("Find".into()),
            x: 4,
            y: 5,
            w: 20,
            h: 10,
            ..Default::default()
        }];
        assert_eq!(c.observe([80, 50], controls.clone(), None).unwrap(), n);
        let table = read(t, ev::AX_ELEMENTS);
        assert_eq!(table["table"], format!("w{n}"));
        assert_eq!(table["elements"], json!(controls));
    }

    fn notice(id: Value, state: &str, revision: Option<&str>) -> Value {
        let mut data = json!({"task_id":id,"state":state,"title":"Find","origin":"user"});
        if let Some(id) = revision {
            data["revision_id"] = json!(id);
        }
        data
    }

    fn command(n: u32) -> Value {
        json!({"cmds":[{"cmd_id":"c","line":"press #1","mode":"background","frame_seq":n,"seq":n,"element":{"n":1,"table":format!("w{n}")}}]})
    }

    fn open(offer: Value) -> (Test, MemTransport) {
        let (a, mut t) = mem_pair();
        let mut c = WindowClient::begin_steering(a, "Fixture").unwrap();
        let create = read(&mut t, ev::SESSION_CREATE);
        assert_eq!(create["capabilities"], json!(["ax.elements", "task.steer"]));
        assert_eq!(create["confirmations"], true);
        assert_eq!(create["mode"], "background");
        send(
            &mut t,
            ev::SESSION_CREATED,
            json!({"session":"s","brain":"test","task_steering":offer}),
        );
        assert_eq!(c.poll(Duration::ZERO).unwrap(), Some(Update::Ready));
        frame(&mut c, &mut t, 1);
        c.task("old goal").unwrap();
        assert_eq!(read(&mut t, ev::INPUT_TEXT_APPEND), json!({"text":"old goal"}));
        assert!(!c.can_steer());
        (c, t)
    }

    #[test]
    fn per_task_veto_cannot_be_overridden_by_another_status_event() {
        let (mut c, mut t) = open(json!(true));
        let mut blocked = notice(json!("1"), "active", None);
        blocked["task_steering"] = json!(false);
        for update in [blocked, notice(json!("1"), "active", None)] {
            send(&mut t, ev::TASK_UPDATED, update);
            assert_eq!(c.poll(Duration::ZERO).unwrap(), Some(Update::Progress));
            assert!(!c.can_steer());
        }
        assert!(c.request_steering(ID).is_err());
    }

    fn active() -> (Test, MemTransport) {
        let (mut c, mut t) = open(json!(true));
        send(&mut t, ev::TASK_UPDATED, notice(json!(1), "active", None));
        assert_eq!(c.poll(Duration::ZERO).unwrap(), Some(Update::Progress));
        assert!(c.can_steer());
        (c, t)
    }

    fn stopping() -> (Test, MemTransport) {
        let (mut c, mut t) = active();
        send(&mut t, ev::LABEL_UPDATED, json!({"label":"thinking"}));
        c.request_steering(ID).unwrap();
        assert_eq!(
            read(&mut t, ev::INPUT_NACK),
            json!({"scope":"escape","cmd_ids":[],"released":[],"revision_task":"1","revision_id":ID})
        );
        assert!(!c.can_steer() && !c.steering_ready());
        (c, t)
    }

    fn editing() -> (Test, MemTransport) {
        let (mut c, mut t) = stopping();
        send(&mut t, ev::CLOCK_REPORT, json!({}));
        assert_eq!(c.poll(Duration::ZERO).unwrap(), Some(Update::Progress));
        assert!(!c.steering_ready());
        send(&mut t, ev::TASK_UPDATED, notice(json!("1"), "stopped", Some(ID)));
        assert_eq!(c.poll(Duration::ZERO).unwrap(), Some(Update::Progress));
        assert!(c.steering_ready());
        (c, t)
    }

    fn starting() -> (Test, MemTransport) {
        let (mut c, mut t) = editing();
        frame(&mut c, &mut t, 2);
        c.revise("换成蓝色").unwrap();
        assert_eq!(
            read(&mut t, ev::INPUT_TEXT_APPEND),
            json!({"text":"换成蓝色","revision_id":ID})
        );
        assert!(!c.can_steer() && !c.steering_ready());
        (c, t)
    }

    fn resumed() -> (Test, MemTransport) {
        let (mut c, mut t) = starting();
        send(&mut t, ev::TASK_UPDATED, notice(json!("2"), "active", Some(ID)));
        assert_eq!(c.poll(Duration::ZERO).unwrap(), Some(Update::Progress));
        assert!(c.can_steer());
        (c, t)
    }

    fn review() -> Value {
        json!({"confirm_id":"r","cmd_id":"c","summary":"Review","operation":"type #1 \"蓝色\"","countdown_s":25,"element_table":"w2"})
    }

    fn writing() -> Value {
        let mut data = command(2);
        data["cmds"][0]["line"] = json!("type #1 \"蓝色\"");
        data["cmds"][0]["ax_only"] = json!(true);
        data
    }

    fn approved() -> (Test, MemTransport) {
        let (mut c, mut t) = resumed();
        send(&mut t, ev::CONFIRM_REQUEST, review());
        assert!(matches!(c.poll(Duration::ZERO), Ok(Some(Update::Review(_)))));
        assert!(!c.can_steer());
        c.confirm("r", true).unwrap();
        assert_eq!(read(&mut t, ev::CONFIRM_REPLY)["approved"], true);
        (c, t)
    }

    #[test]
    fn same_pipe_new_table_only_delta_then_new_user_task() {
        let (mut c, mut t) = approved();
        send(&mut t, ev::COMMANDS, writing());
        assert!(matches!(
            c.poll(Duration::ZERO),
            Ok(Some(Update::Execute { approved: true, .. }))
        ));
        assert!(!c.can_steer());
        c.finish("c", true).unwrap();
        assert!(!c.can_steer());
        let mut second = review();
        second["cmd_id"] = json!("next");
        second["confirm_id"] = json!("again");
        send(&mut t, ev::CONFIRM_REQUEST, second);
        assert!(c.poll(Duration::ZERO).is_err());
    }

    #[test]
    fn revised_task_requires_exact_approved_uia_write() {
        let (mut c, mut t) = resumed();
        send(&mut t, ev::COMMANDS, writing());
        assert!(c.poll(Duration::ZERO).is_err());
        let (mut c, mut t) = resumed();
        let mut press = review();
        press["operation"] = json!("press #1");
        send(&mut t, ev::CONFIRM_REQUEST, press);
        assert!(c.poll(Duration::ZERO).is_err());
        for (key, value) in [
            ("ax_only", json!(false)),
            ("task_id", json!(1)),
            ("target", json!({"x":5,"y":12})),
            ("line", json!("type #1 \"red\"")),
            ("element", json!({"table":"w1","n":1})),
            ("revision_id", json!(ID)),
        ] {
            let (mut c, mut t) = approved();
            let mut cmd = writing();
            cmd["cmds"][0][key] = value;
            send(&mut t, ev::COMMANDS, cmd);
            assert!(c.poll(Duration::ZERO).is_err(), "{key}");
        }
    }

    #[test]
    fn amended_write_must_be_a_real_bounded_field() {
        for role in ["button", "OCRText", "tab"] {
            let (mut c, mut t) = resumed();
            c.controls[0].role = role.into();
            send(&mut t, ev::CONFIRM_REQUEST, review());
            assert!(c.poll(Duration::ZERO).is_err());
        }
        for value in [" ".into(), "x".repeat(513), "one\ntwo".into()] {
            let (mut c, mut t) = resumed();
            let mut request = review();
            request["operation"] = json!(format!("type #1 {}", json!(value)));
            send(&mut t, ev::CONFIRM_REQUEST, request);
            assert!(c.poll(Duration::ZERO).is_err());
        }
    }

    #[test]
    fn offer_and_user_origin_are_both_required() {
        for offer in [json!(false), Value::Null, json!(1), json!("true")] {
            let (mut c, mut t) = open(offer);
            send(&mut t, ev::TASK_UPDATED, notice(json!("one"), "active", None));
            c.poll(Duration::ZERO).unwrap();
            assert!(!c.can_steer());
            assert!(c.request_steering(ID).is_err());
            assert_eq!(
                read(&mut t, ev::INPUT_NACK),
                json!({"scope":"escape","cmd_ids":[],"released":[]})
            );
        }
        let (mut c, mut t) = open(json!(true));
        let mut data = notice(json!("one"), "active", None);
        data["origin"] = json!("model");
        send(&mut t, ev::TASK_UPDATED, data);
        c.poll(Duration::ZERO).unwrap();
        assert!(!c.can_steer());
    }

    #[test]
    fn old_queue_approval_or_safety_cannot_be_reused() {
        let (mut c, mut t) = active();
        send(&mut t, ev::COMMANDS, command(1));
        assert!(c.request_steering(ID).is_err());
        assert!(read(&mut t, ev::INPUT_NACK).get("revision_id").is_none());
        let (mut c, mut t) = active();
        send(
            &mut t,
            ev::CONFIRM_REQUEST,
            json!({"confirm_id":"r","cmd_id":"c","summary":"Review","operation":"press #1","countdown_s":15,"element_table":"w1"}),
        );
        assert!(matches!(c.poll(Duration::ZERO), Ok(Some(Update::Review(_)))));
        assert!(!c.can_steer());
        c.confirm("r", true).unwrap();
        assert!(!c.can_steer());
        let (mut c, mut t) = active();
        send(&mut t, ev::SAFETY_STARTED, json!({}));
        c.poll(Duration::ZERO).unwrap();
        assert!(!c.can_steer());
    }

    #[test]
    fn invalid_nonce_replay_or_wrong_session_is_terminal() {
        for id in [
            ID.to_ascii_uppercase(),
            ID.replace("-47", "-17"),
            ID.replace("-b3", "-f3"),
            "".into(),
        ] {
            let (mut c, _t) = active();
            assert!(c.request_steering(&id).is_err());
            assert!(c.closed);
        }
        let (mut c, _t) = resumed();
        assert!(c.request_steering(ID).is_err());
        let (mut c, mut t) = stopping();
        t.send_text(encode(
            ev::TASK_UPDATED,
            Some("other"),
            0.0,
            2,
            &notice(json!(1), "stopped", Some(ID)),
        ))
        .unwrap();
        assert!(c.poll(Duration::ZERO).is_err());
    }

    #[test]
    fn old_stop_must_match_both_ids_and_state() {
        for data in [
            notice(json!(1), "stopped", None),
            notice(json!(1), "stopped", Some(NEXT)),
            notice(json!(2), "stopped", Some(ID)),
            notice(json!(1), "active", Some(ID)),
        ] {
            let (mut c, mut t) = stopping();
            send(&mut t, ev::TASK_UPDATED, data);
            assert!(c.poll(Duration::ZERO).is_err());
            assert!(!c.steering_ready());
        }
    }

    #[test]
    fn amendment_requires_fresh_frame_and_bounded_plain_text() {
        let (mut c, _t) = editing();
        assert!(c.revise("change").is_err());
        for d in [" ".into(), "\u{202e}".into(), "a\nb".into(), "字".repeat(1801)] {
            let (mut c, mut t) = editing();
            frame(&mut c, &mut t, 2);
            assert!(c.revise(&d).is_err());
            assert!(c.closed);
        }
        let (mut c, mut t) = editing();
        frame(&mut c, &mut t, 2);
        send(&mut t, ev::COMMANDS, command(1));
        assert!(c.revise("do something else").is_err());
        assert!(read(&mut t, ev::INPUT_NACK).get("revision_id").is_none());
    }

    #[test]
    fn queued_input_before_fresh_observation_or_empty_table_stops_the_pipe() {
        for stale in [true, false] {
            let (mut c, mut t) = editing();
            let controls = if stale {
                send(&mut t, ev::COMMANDS, command(1));
                c.controls.clone()
            } else {
                Vec::new()
            };
            assert!(c.observe([80, 50], controls, None).is_err());
            assert!(c.closed && c.revise("blue").is_err());
            assert!(read(&mut t, ev::INPUT_NACK).get("revision_id").is_none());
        }
    }

    #[test]
    fn command_before_active_wrong_active_or_stale_frame_is_terminal() {
        for (mut c, mut t) in [stopping(), editing(), starting()] {
            send(&mut t, ev::COMMANDS, command(1));
            assert!(c.poll(Duration::ZERO).is_err());
            assert!(c.closed);
        }
        let mut model = notice(json!("2"), "active", Some(ID));
        model["origin"] = json!("model");
        for data in [
            notice(json!(1), "active", Some(ID)),
            notice(json!(2), "active", None),
            notice(json!("2"), "active", Some(NEXT)),
            model,
        ] {
            let (mut c, mut t) = starting();
            send(&mut t, ev::TASK_UPDATED, data);
            assert!(c.poll(Duration::ZERO).is_err());
        }
        let (mut c, mut t) = resumed();
        send(
            &mut t,
            ev::COMMANDS,
            json!({"cmds":[{"line":"wait 10","seq":1,"frame_seq":1,"cmd_id":"w","mode":"background"}]}),
        );
        assert!(c.poll(Duration::ZERO).is_err());
    }

    #[test]
    fn deadline_does_not_reset_on_progress_or_user_edit() {
        for (mut c, mut t) in [stopping(), editing(), starting()] {
            c.steer.revision.as_mut().unwrap().start -= Duration::from_secs(76);
            send(&mut t, ev::LABEL_UPDATED, json!({"label":"thinking"}));
            assert!(c.poll(Duration::ZERO).is_err());
            assert!(c.closed && !c.can_steer() && !c.steering_ready());
        }
    }
}
