//! Mandarin push-to-talk. No audio or transcripts are persisted. Only the
//! final may fill the editor. Interim text is paint-only and bound to one job.
use crate::preferences::Shortcut;
use std::io::BufRead;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
    mpsc,
};
use std::time::{Duration, Instant};

pub const RATE: usize = 16000;
pub const LIMIT: usize = 30;
pub const DEADLINE: Duration = Duration::from_secs(50);
pub const PREVIEW: Duration = Duration::from_millis(1250);
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Failure {
    Device,
    Nothing,
    Missing,
    Timeout,
    Cancelled,
    Decode,
    Changed,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Trigger {
    Chord(Shortcut),
    Button,
    Space,
}
impl Trigger {
    /// Only the exact registered combination (or the held button). Releasing
    /// any component ends the recording, even if another window has focus.
    pub fn down(self, mut pressed: impl FnMut(u32) -> bool) -> bool {
        match self {
            Self::Button => pressed(1),
            Self::Space => pressed(32),
            Self::Chord(s) => {
                pressed(s.key)
                    && [(2, 17), (4, 16), (1, 18)]
                        .iter()
                        .all(|&(mask, key)| s.modifiers & mask == 0 || pressed(key))
            }
        }
    }
}
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Stage {
    Opening,
    Listening,
    Decoding,
    Review,
}
#[derive(Debug)]
pub enum Notice {
    Stage(Stage),
    Partial(String),
    Review(String),
    Done(Result<String, Failure>),
}

pub struct Job {
    pub stage: Stage,
    pub original: String,
    rx: mpsc::Receiver<Notice>,
    cancel: Arc<AtomicBool>,
    since: Instant,
    pending: Option<String>,
}

impl Job {
    pub fn start(
        original: String,
        work: impl FnOnce(&AtomicBool, &mpsc::Sender<Notice>) -> Result<String, Failure> + Send + 'static,
    ) -> Result<Self, Failure> {
        let cancel = Arc::new(AtomicBool::new(false));
        let flag = cancel.clone();
        let (tx, rx) = mpsc::channel();
        std::thread::Builder::new()
            .name("speech".into())
            .spawn(move || {
                let res = work(&flag, &tx);
                if !flag.load(Ordering::Acquire) {
                    let _ = tx.send(Notice::Done(res));
                }
            })
            .map_err(|_| Failure::Device)?;
        Ok(Self {
            stage: Stage::Opening,
            original,
            rx,
            cancel,
            since: Instant::now(),
            pending: None,
        })
    }
    /// Only a successfully finished helper can enter the local review period.
    /// A partial is never eligible for editing, including when the pipe closes.
    pub fn accept(&mut self) -> Option<String> {
        self.pending.take()
    }
    pub fn poll(&mut self) -> Option<Notice> {
        if self.stage == Stage::Review {
            return if self.since.elapsed() >= PREVIEW {
                self.accept().map(|text| Notice::Done(Ok(text)))
            } else {
                None
            };
        }
        let max = match self.stage {
            Stage::Opening => Duration::from_secs(6),
            Stage::Listening => Duration::from_secs(LIMIT as u64 + 3),
            Stage::Decoding => DEADLINE + Duration::from_secs(2),
            Stage::Review => unreachable!(),
        };
        if self.since.elapsed() > max {
            return Some(Notice::Done(Err(Failure::Timeout)));
        }
        match self.rx.try_recv() {
            Ok(Notice::Stage(stage)) => {
                self.stage = stage;
                self.since = Instant::now();
                Some(Notice::Stage(stage))
            }
            Ok(Notice::Done(Ok(text))) => {
                self.stage = Stage::Review;
                self.since = Instant::now();
                self.pending = Some(text.clone());
                Some(Notice::Review(text))
            }
            Ok(Notice::Partial(_)) if self.stage != Stage::Listening => None,
            Ok(done) => Some(done),
            Err(mpsc::TryRecvError::Empty) => None,
            Err(_) => Some(Notice::Done(Err(Failure::Decode))),
        }
    }
}
impl Drop for Job {
    fn drop(&mut self) {
        self.cancel.store(true, Ordering::Release);
    }
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "lowercase")]
enum Frame {
    Partial(String),
    Final(String),
}

/// Parse complete, bounded, UTF-8 NDJSON records only. A missing, duplicated
/// or non-terminal final is a protocol error, even after usable previews.
pub fn read_stream(mut input: impl BufRead, mut preview: impl FnMut(String)) -> Result<String, Failure> {
    use std::io::Read;
    let mut line = Vec::new();
    let mut result = None;
    for _ in 0..=LIMIT * 2 + 2 {
        line.clear();
        let n = input
            .by_ref()
            .take(16_033)
            .read_until(b'\n', &mut line)
            .map_err(|_| Failure::Decode)?;
        if n == 0 {
            return result.ok_or(Failure::Decode);
        }
        if result.is_some() || n > 16_032 || line.last() != Some(&b'\n') {
            return Err(Failure::Decode);
        }
        match serde_json::from_slice(&line).map_err(|_| Failure::Decode)? {
            Frame::Partial(s) => match transcript(s.as_bytes()) {
                Ok(text) => preview(text),
                Err(Failure::Nothing) => {}
                Err(e) => return Err(e),
            },
            Frame::Final(s) => result = Some(transcript(s.as_bytes())?),
        }
    }
    Err(Failure::Decode)
}

/// No invisible control sequences, command interpretation or partial output.
pub fn transcript(bytes: &[u8]) -> Result<String, Failure> {
    let raw = std::str::from_utf8(bytes).map_err(|_| Failure::Decode)?;
    let text = raw.trim().replace(['\n', '\r'], " ");
    if text.is_empty() || !text.chars().any(char::is_alphanumeric) {
        return Err(Failure::Nothing);
    }
    if text.chars().any(char::is_control) || text.chars().count() > 2000 {
        return Err(Failure::Decode);
    }
    Ok(text)
}

pub fn audible(pcm: &[u8]) -> bool {
    if pcm.len() < RATE / 2 || pcm.len() > RATE * 2 * LIMIT || pcm.len() % 2 != 0 {
        return false;
    }
    // Require several non-silent 20ms windows. An isolated click is not a word.
    pcm.chunks_exact(640)
        .filter(|frame| {
            let sum: i64 = frame
                .chunks_exact(2)
                .map(|p| i64::from(i16::from_le_bytes([p[0], p[1]])).pow(2))
                .sum();
            sum > 320 * 70 * 70
        })
        .take(5)
        .count()
        >= 5
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn release_any_key_or_button_stops_listening() {
        let trigger = Trigger::Chord(Shortcut { modifiers: 3, key: 82 });
        assert!(trigger.down(|k| [17, 18, 82].contains(&k)));
        for up in [17, 18, 82] {
            assert!(!trigger.down(|k| k != up));
        }
        assert!(!Trigger::Button.down(|_| false));
        assert!(Trigger::Button.down(|k| k == 1));
        assert!(Trigger::Space.down(|k| k == 32));
        assert!(!Trigger::Space.down(|_| false));
    }
    #[test]
    fn no_click_silence_or_oversize_audio() {
        let mut pcm = vec![0; RATE * 2];
        assert!(!audible(&pcm));
        pcm[1] = 120;
        assert!(!audible(&pcm));
        pcm[..3200].fill(11);
        assert!(audible(&pcm));
        assert!(!audible(&pcm[..3200]));
        assert!(!audible(&vec![8; RATE * 2 * LIMIT + 2]));
    }
    #[test]
    fn command_like_speech_is_just_editable_text() {
        assert_eq!(
            transcript("点击发送\nclick 1 2".as_bytes()).unwrap(),
            "点击发送 click 1 2"
        );
        for data in [b"".as_slice(), b"\xFF", b"a\0b", b"??", "字".repeat(2001).as_bytes()] {
            assert!(transcript(data).is_err());
        }
    }
    #[test]
    fn stream_replaces_partials_and_requires_one_complete_final() {
        let mut shown = Vec::new();
        let stream = "{\"partial\":\"明\"}\n{\"partial\":\"明天\"}\n{\"final\":\"明天 3pm\"}\n";
        assert_eq!(read_stream(stream.as_bytes(), |s| shown.push(s)).unwrap(), "明天 3pm");
        assert_eq!(shown, ["明", "明天"]);
        for broken in [
            "",
            "{\"partial\":\"do not send\"}\n",
            "{\"final\":\"missing newline\"}",
            "{\"final\":\"a\"}\n{\"partial\":\"b\"}\n",
            "{\"partial\":\"a\",\"final\":\"b\"}\n",
            "{\"final\":\"a\"}\n{\"final\":\"b\"}\n",
            "{\"final\":\"x\\u0000y\"}\n",
            &"a".repeat(16_040),
        ] {
            assert!(read_stream(broken.as_bytes(), |_| {}).is_err());
        }
    }

    #[test]
    fn preview_cancel_and_final_review_are_scoped_to_one_clip() {
        let (sent, ready) = mpsc::channel();
        let mut job = Job::start("keep".into(), move |_, tx| {
            tx.send(Notice::Stage(Stage::Listening)).unwrap();
            tx.send(Notice::Partial("old".into())).unwrap();
            tx.send(Notice::Partial("new".into())).unwrap();
            tx.send(Notice::Stage(Stage::Decoding)).unwrap();
            tx.send(Notice::Partial("late".into())).unwrap();
            sent.send(()).unwrap();
            Ok("final".into())
        })
        .unwrap();
        ready.recv_timeout(Duration::from_secs(2)).unwrap();
        assert!(matches!(job.poll(), Some(Notice::Stage(Stage::Listening))));
        for expected in ["old", "new"] {
            assert!(matches!(job.poll(), Some(Notice::Partial(s)) if s == expected));
            assert!(job.accept().is_none());
        }
        assert!(matches!(job.poll(), Some(Notice::Stage(Stage::Decoding))));
        assert!(job.poll().is_none()); // late pre-release hypothesis
        let start = Instant::now();
        loop {
            if let Some(result) = job.poll() {
                assert!(matches!(result, Notice::Review(s) if s == "final"));
                break;
            }
            assert!(start.elapsed() < Duration::from_secs(2));
            std::thread::yield_now();
        }
        assert!(job.poll().is_none());
        assert_eq!(job.original, "keep");
        job.since = Instant::now() - Duration::from_secs(2);
        assert!(matches!(job.poll(), Some(Notice::Done(Ok(s))) if s == "final"));
        assert!(job.accept().is_none() && job.poll().is_none());
    }

    #[test]
    fn cancellation_signals_worker_and_a_stuck_stage_has_a_deadline() {
        let (tx, rx) = mpsc::channel();
        let mut job = Job::start("original".into(), move |cancel, _| {
            while !cancel.load(Ordering::Acquire) {
                std::thread::sleep(Duration::from_millis(2));
            }
            tx.send(()).unwrap();
            Ok("late".into())
        })
        .unwrap();
        for stage in [Stage::Opening, Stage::Listening, Stage::Decoding] {
            job.stage = stage;
            job.since = Instant::now() - Duration::from_secs(60);
            assert!(matches!(job.poll(), Some(Notice::Done(Err(Failure::Timeout)))));
        }
        drop(job);
        rx.recv_timeout(Duration::from_secs(2)).unwrap();
    }
}
