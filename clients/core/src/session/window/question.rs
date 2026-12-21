//! One clarification is bound to one active user task. It has no approval
//! fields and cannot stand in for review, a correction or an observation.
use super::*;
use serde::Deserialize;
use serde_json::Value;

#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Question {
    task_id: String,
    question_id: String,
    pub prompt: String,
    pub timeout_s: u64,
}

fn plain(text: &str) -> bool {
    let text = text.trim();
    (1..=1000).contains(&text.chars().count())
        && !text.chars().any(|c| {
            c.is_control()
                || (c.is_whitespace() && c != ' ')
                || matches!(c, '\u{200b}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{feff}')
        })
}

impl Question {
    /// The native reply editor uses exactly the wire checks before clearing
    /// the user's text. This is a clarification, never an approval.
    pub fn reply_text(text: &str) -> Option<&str> {
        plain(text).then(|| text.trim())
    }
}

#[derive(Default)]
pub(super) struct State {
    offered: bool,
    active: Option<String>,
    pending: Option<(Question, Instant)>,
    seen: HashSet<String>,
    needs_frame: bool,
}

impl State {
    pub(super) fn new(offered: bool) -> Self {
        Self {
            offered,
            ..Self::default()
        }
    }
    pub(super) fn waiting(&self) -> bool {
        self.pending.is_some()
    }
    pub(super) fn blocked(&self) -> bool {
        self.waiting() || self.needs_frame
    }
    pub(super) fn observed(&mut self) {
        self.needs_frame = false;
    }
    pub(super) fn track(&mut self, data: &Value) {
        if !self.offered {
            return;
        }
        if data["state"] == "active" && data["origin"] == "user" && data.get("revision_id").is_none() {
            let id = &data["task_id"];
            self.active = id
                .as_u64()
                .map(|n| n.to_string())
                .or_else(|| id.as_str().map(str::to_owned));
        } else if data["state"] == "active"
            || self.active.as_ref().is_some_and(|s| {
                let id = &data["task_id"];
                id.as_str() == Some(s.as_str()) || id.as_u64().is_some_and(|n| n.to_string() == *s)
            })
        {
            self.active = None;
        }
    }
    pub(super) fn receive(&mut self, data: Value) -> Result<Question, String> {
        let question: Question = serde_json::from_value(data).map_err(|_| "invalid question")?;
        if !self.offered
            || self.blocked()
            || self.active.as_ref() != Some(&question.task_id)
            || question.task_id.is_empty()
            || question.task_id.starts_with('0')
            || !question.task_id.bytes().all(|b| b.is_ascii_digit())
            || question.question_id.len() != 32
            || !question
                .question_id
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            || !(1..=180).contains(&question.timeout_s)
            || !plain(&question.prompt)
            || !self.seen.insert(question.question_id.clone())
        {
            return Err("unbound or invalid question".into());
        }
        self.pending = Some((question.clone(), Instant::now()));
        Ok(question)
    }
}

impl<T: Transport> WindowClient<T> {
    pub fn begin_interactive(pipe: T, app: &str, pictures: bool, steer: bool) -> Result<Self, String> {
        let feature = if steer {
            Feature::QuestionsAndSteering
        } else {
            Feature::Questions
        };
        Self::open(pipe, app, Mode::Background, pictures, None, feature)
    }

    /// Use the instant the question was received, not when a UI became ready.
    pub fn answer_deadline(&self, question: &Question) -> Option<Instant> {
        let (owner, since) = self.questions.pending.as_ref()?;
        if self.closed || owner != question {
            return None;
        }
        since.checked_add(Duration::from_secs(owner.timeout_s))
    }

    pub fn answer(&mut self, question: &Question, text: &str) -> Result<(), String> {
        let (owner, since) = self.questions.pending.as_ref().ok_or("no pending question")?;
        let answer = Question::reply_text(text).ok_or("stale or invalid reply")?;
        if self.closed || owner != question || since.elapsed() >= Duration::from_secs(owner.timeout_s) {
            return Err("stale or invalid reply".into());
        }
        self.questions.pending = None;
        self.questions.needs_frame = true;
        self.send(
            ev::TASK_ANSWER,
            &json!({
                "task_id":question.task_id, "question_id":question.question_id, "answer":answer
            }),
        )
        .inspect_err(|_| self.closed = true)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reply_editor_and_transport_share_the_same_plain_text_boundary() {
        assert_eq!(Question::reply_text("  靠左  "), Some("靠左"));
        assert!(Question::reply_text(&"甲".repeat(1000)).is_some());
        for s in [
            "",
            " ",
            "a\u{a0}b",
            "a\u{2060}b",
            "a\u{200b}b",
            "a\nb",
            "a\tb",
            &"甲".repeat(1001),
        ] {
            assert_eq!(Question::reply_text(s), None);
        }
    }
}
