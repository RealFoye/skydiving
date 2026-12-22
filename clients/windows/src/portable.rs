//! A task-scoped planner communicating only through two inherited pipes.
use crate::{desktop::Issue, service::Setup};
use freefall_client_core::transport::{Incoming, Transport};
use std::io::{BufRead, BufReader, Read, Write};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::mpsc::{self, Receiver, SyncSender};
use std::time::Duration;

fn runtime() -> Option<PathBuf> {
    let root = std::env::current_exe().ok()?.parent()?.join("brain");
    let python = root.join("python.exe");
    (python.is_file() && root.join("Lib/site-packages/freefall/server/portable.py").is_file()).then_some(python)
}

pub fn available() -> bool {
    cfg!(windows) && runtime().is_some()
}

pub(crate) struct Worker {
    child: Child,
    tx: SyncSender<String>,
    rx: Receiver<String>,
}

impl Drop for Worker {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

pub(crate) fn command(account: bool, module: &str) -> Result<Command, Issue> {
    if !available() {
        return Err(Issue::NoBrain);
    }
    let path = runtime().ok_or(Issue::NoBrain)?;
    let mut cmd = Command::new(&path);
    cmd.current_dir(path.parent().ok_or(Issue::NoBrain)?)
        .args(["-I", "-B", "-m", module])
        .env_clear()
        // Config declares default paths at import time. This pipe worker
        // must not inherit the real profile, model tokens or proxy variables.
        .env("USERPROFILE", path.with_file_name("isolated"))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    for key in ["SystemRoot", "WINDIR", "TEMP", "TMP"] {
        if let Some(v) = std::env::var_os(key) {
            cmd.env(key, v);
        }
    }
    // Only the subscription helper receives the OS paths required by Codex.
    if account {
        for key in ["LOCALAPPDATA", "APPDATA", "USERPROFILE"] {
            if let Some(v) = std::env::var_os(key) {
                cmd.env(key, v);
            }
        }
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x0800_0000);
    }
    Ok(cmd)
}

pub struct Login(Child);
impl Login {
    pub fn begin() -> Result<Self, Issue> {
        command(true, "freefall.providers.plan_login")?
            .arg("login")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .spawn()
            .map(Self)
            .map_err(|_| Issue::NoBrain)
    }
    pub fn result(&mut self) -> Option<i32> {
        match self.0.try_wait() {
            Ok(None) => None,
            Ok(Some(exit)) => Some(exit.code().unwrap_or(5)),
            Err(_) => Some(5),
        }
    }
}
impl Drop for Login {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

impl Worker {
    pub fn start(setup: &Setup) -> Result<Self, Issue> {
        let mut cmd = command(
            setup.provider == crate::service::Provider::ChatGPT,
            "freefall.server.portable",
        )?;
        let setup = serde_json::json!({
            "provider": setup.provider,
            "key": setup.key,
            "model": setup.model,
            "features": ["gestures", "recovery"],
        })
        .to_string();
        let mut child = cmd.spawn().map_err(|_| Issue::NoBrain)?;
        let mut input = child.stdin.take().expect("piped stdin");
        let mut output = BufReader::new(child.stdout.take().expect("piped stdout"));
        let (tx, requests) = mpsc::sync_channel::<String>(1);
        let (replies, rx) = mpsc::sync_channel(1);
        let worker = Self { child, tx, rx };
        std::thread::Builder::new()
            .name("planner-pipe".into())
            .spawn(move || {
                for message in std::iter::once(setup).chain(requests) {
                    if writeln!(input, "{message}").is_err() || input.flush().is_err() {
                        break;
                    }
                    let mut line = String::new();
                    if output.by_ref().take(40003).read_line(&mut line).is_err() || !line.ends_with('\n') {
                        break;
                    }
                    let raw = line.trim_end_matches(['\r', '\n']);
                    if raw.len() > 40000 || replies.send(raw.to_owned()).is_err() {
                        break;
                    }
                }
            })
            .map_err(|_| Issue::NoBrain)?;
        Ok(worker)
    }
}

impl Transport for Worker {
    fn send_text(&mut self, text: String) -> Result<(), String> {
        if text.len() > 3_100_000 || text.contains(['\n', '\r']) {
            return Err("invalid frame".into());
        }
        self.tx.try_send(text).map_err(|_| "planner stopped".into())
    }
    fn send_binary(&mut self, _: Vec<u8>) -> Result<(), String> {
        Err("text only".into())
    }
    fn recv(&mut self, timeout: Duration) -> Result<Option<Incoming>, String> {
        match self.rx.recv_timeout(timeout) {
            Ok(text) => Ok(Some(Incoming::Text(text))),
            Err(mpsc::RecvTimeoutError::Timeout) => Ok(None),
            Err(mpsc::RecvTimeoutError::Disconnected) => Ok(Some(Incoming::Closed)),
        }
    }
}

/// Bidirectional transport for the same v1 router as the native clients.
/// Unlike /v1/window, either end can talk first. Keep reads and writes
/// independent, bound both queues and never block the window's stop handler.
pub struct SessionWorker {
    child: Child,
    tx: SyncSender<(bool, Vec<u8>)>,
    rx: Receiver<String>,
    pictures: bool,
}

impl Drop for SessionWorker {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

impl SessionWorker {
    pub fn start(setup: &Setup, pictures: bool) -> Result<Self, Issue> {
        Self::spawn_framed(setup, pictures, "session")
    }

    /// Start the full-desktop /v1/session worker (no single-window cage).
    pub fn start_desktop(setup: &Setup, pictures: bool) -> Result<Self, Issue> {
        Self::spawn_framed(setup, pictures, "desktop")
    }

    fn spawn_framed(setup: &Setup, pictures: bool, arg: &str) -> Result<Self, Issue> {
        use crate::service::Provider;
        setup.validate().map_err(|_| Issue::Model)?;
        if matches!(setup.provider, Provider::Existing | Provider::Sample) {
            return Err(Issue::Model);
        }
        if pictures && setup.provider == Provider::DeepSeek {
            return Err(Issue::VisionUnavailable);
        }
        let mut child = command(setup.provider == Provider::ChatGPT, "freefall.server.portable")?
            .arg(arg)
            .spawn()
            .map_err(|_| Issue::NoBrain)?;
        let mut input = child.stdin.take().expect("piped stdin");
        let mut output = BufReader::new(child.stdout.take().expect("piped stdout"));
        let (tx, requests) = mpsc::sync_channel::<(bool, Vec<u8>)>(12);
        let (replies, rx) = mpsc::sync_channel(32);
        let worker = Self {
            child,
            tx,
            rx,
            pictures,
        };
        let setup = serde_json::json!({
            "provider": setup.provider, "key": setup.key, "model": setup.model, "pictures": pictures,
        })
        .to_string();
        std::thread::Builder::new()
            .name("session-write".into())
            .spawn(move || {
                if writeln!(input, "{setup}").is_err() || input.flush().is_err() {
                    return;
                }
                drop(setup);
                for (binary, bytes) in requests {
                    let tag = (bytes.len() as u32) | ((binary as u32) << 31);
                    if input.write_all(&tag.to_le_bytes()).is_err()
                        || input.write_all(&bytes).is_err()
                        || input.flush().is_err()
                    {
                        break;
                    }
                }
            })
            .map_err(|_| Issue::NoBrain)?;
        std::thread::Builder::new()
            .name("session-read".into())
            .spawn(move || {
                loop {
                    let mut line = String::new();
                    if output.by_ref().take(1_000_002).read_line(&mut line).is_err() || !line.ends_with('\n') {
                        break;
                    }
                    line.pop();
                    if line.len() > 1_000_000 || replies.send(line).is_err() {
                        break;
                    }
                }
            })
            .map_err(|_| Issue::NoBrain)?;
        Ok(worker)
    }
    fn write(&self, binary: bool, bytes: Vec<u8>) -> Result<(), String> {
        if (binary && !self.pictures) || !(1..=3_100_000).contains(&bytes.len()) {
            return Err("invalid frame".into());
        }
        self.tx.try_send((binary, bytes)).map_err(|_| "session stopped".into())
    }
}

impl Transport for SessionWorker {
    fn send_text(&mut self, text: String) -> Result<(), String> {
        self.write(false, text.into_bytes())
    }
    fn send_binary(&mut self, bytes: Vec<u8>) -> Result<(), String> {
        self.write(true, bytes)
    }
    fn recv(&mut self, timeout: Duration) -> Result<Option<Incoming>, String> {
        match self.rx.recv_timeout(timeout) {
            Ok(text) => Ok(Some(Incoming::Text(text))),
            Err(mpsc::RecvTimeoutError::Timeout) => Ok(None),
            Err(mpsc::RecvTimeoutError::Disconnected) => Ok(Some(Incoming::Closed)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn desktop_vision_allows_chatgpt_and_rejects_deepseek() {
        let deepseek = Setup {
            provider: crate::service::Provider::DeepSeek,
            model: "deepseek-flash".into(),
            key: "synthetic-key".into(),
        };
        assert!(matches!(
            SessionWorker::start_desktop(&deepseek, true),
            Err(Issue::VisionUnavailable)
        ));
        let chatgpt = Setup {
            provider: crate::service::Provider::ChatGPT,
            model: String::new(),
            key: String::new(),
        };
        // On macOS without bundled python.exe this returns NoBrain, never VisionUnavailable.
        assert!(!matches!(
            SessionWorker::start_desktop(&chatgpt, true),
            Err(Issue::VisionUnavailable)
        ));
    }
}
