//! Mandarin push-to-talk. No audio or transcripts are persisted. Only the
//! resulting editable request crosses the UI boundary, never a tool action.
use crate::preferences::Shortcut;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
    mpsc,
};
use std::time::{Duration, Instant};

pub const RATE: usize = 16000;
pub const LIMIT: usize = 30;
pub const DEADLINE: Duration = Duration::from_secs(50);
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
}
#[derive(Debug)]
pub enum Notice {
    Stage(Stage),
    Done(Result<String, Failure>),
}

pub struct Job {
    pub stage: Stage,
    pub original: String,
    rx: mpsc::Receiver<Notice>,
    cancel: Arc<AtomicBool>,
    since: Instant,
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
        })
    }
    pub fn poll(&mut self) -> Option<Notice> {
        let max = match self.stage {
            Stage::Opening => Duration::from_secs(6),
            Stage::Listening => Duration::from_secs(LIMIT as u64 + 3),
            Stage::Decoding => DEADLINE + Duration::from_secs(2),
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
