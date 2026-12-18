//! The Windows client against the real Python brain (fake model, fake OS
//! backends, any OS): session.create says platform windows, so the brain
//! plans ctrl, never cmd (the Windows key). Dry-run: nothing is posted.
//!
//! Runs when FREEFALL_PYTHON points at a Python with the brain installed
//! (`make test-clients` sets it); skipped otherwise.

use std::io::{BufRead, BufReader};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use freefall_client_core::fakes;
use freefall_client_core::protocol::BrainEvent;
use freefall_client_core::transport::WsTransport;
use freefall_client_core::{Client, ClientConfig};

struct Brain(Child);

impl Drop for Brain {
    fn drop(&mut self) {
        drop(self.0.stdin.take());
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn brain() -> Option<(Brain, String)> {
    start_brain(None)
}
fn start_brain(window: Option<&str>) -> Option<(Brain, String)> {
    let Ok(python) = std::env::var("FREEFALL_PYTHON") else {
        eprintln!("skipped: set FREEFALL_PYTHON to a Python with the brain installed");
        return None;
    };
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("..");
    let data = root.join(".scratch").join("fake-brain-platform");
    std::fs::create_dir_all(&data).unwrap();
    let mut cmd = Command::new(python);
    cmd.arg(root.join("clients").join("scripts").join("fake_brain.py"));
    if let Some(version) = window {
        cmd.args(["--window-protocol", version]);
        let script = data.join(format!("window-script-{version}.json"));
        let body = if version == "3" {
            r#"{"op":"press","key":"pagedown","label":"翻页"}"#
        } else {
            r#"{"op":"fill","id":1,"text":"模型结果"}"#
        };
        std::fs::write(&script, body).unwrap();
        cmd.args(["--provider", "fake:window-test"])
            .env("FREEFALL_FAKE_SCRIPT_FILE", script);
    }
    let mut child = cmd
        .arg("--data-dir")
        .arg(&data)
        .current_dir(&root)
        .env_remove("OPENAI_API_KEY")
        .env_remove("ANTHROPIC_API_KEY")
        .env_remove("GEMINI_API_KEY")
        .env_remove("OPENROUTER_API_KEY")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::inherit())
        .spawn()
        .expect("start the fake brain");
    let mut line = String::new();
    BufReader::new(child.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let port = line
        .trim()
        .strip_prefix("PORT ")
        .unwrap_or_else(|| panic!("fake brain said {line:?}"))
        .to_string();
    Some((Brain(child), format!("ws://127.0.0.1:{port}/v1/session")))
}

#[test]
fn the_brain_plans_ctrl_for_the_windows_client() {
    let Some((_b, url)) = brain() else { return };
    let (backends, h) = fakes::backends(None);
    let cfg = ClientConfig::new(freefall_windows::CLIENT_NAME);
    assert_eq!(cfg.platform.as_deref(), Some("windows"));
    let t = WsTransport::connect(&url, Duration::from_secs(5)).unwrap();
    let mut c = Client::new(cfg, t, backends);
    c.start(Duration::from_secs(5)).unwrap();
    c.capture_once().unwrap();
    // An instant command: planned without any model.
    c.send_text("zoom in").unwrap();
    let deadline = Instant::now() + Duration::from_secs(15);
    while c.results.is_empty() {
        assert!(Instant::now() < deadline, "no command: {:?}", c.log);
        if let Some(BrainEvent::TaskUpdated(t)) = c.pump(Duration::from_millis(100)).unwrap()
            && t.state == "done"
        {
            break;
        }
    }
    let planned = c.results[0].observed.as_ref().unwrap()["planned"].to_string();
    assert!(planned.contains("key_down control"), "{planned}");
    assert!(!planned.contains("cmd"), "{planned}");
    assert!(h.posted.borrow().is_empty(), "dry-run posts nothing");
}

#[test]
fn draft_needs_no_screen_and_returns_only_inert_content() {
    let Some((_b, url)) = brain() else { return };
    let socket = WsTransport::connect(&url, Duration::from_secs(5)).unwrap();
    // The demo model emits command-shaped text. This path has no input or
    // capture backend and no frame is supplied to the Python service.
    let text = freefall_windows::writing::compose(socket, "写一份测试说明").unwrap();
    assert!(text.contains("click ") && text.contains("done "));
}

#[test]
fn windows_receives_a_proposal_from_the_shared_python_brain_without_acting() {
    proposal("2");
}

#[test]
fn windows_downgrades_observation_for_legacy_window_brain() {
    proposal("1");
}

#[test]
fn windows_negotiates_gestures_and_recovery_with_shared_brain() {
    use freefall_windows::{
        agent::{Mode, Next, Planner, Task},
        desktop::{Gate, gesture::Gesture},
    };
    let Some((_b, url)) = start_brain(Some("3")) else {
        return;
    };
    let socket = WsTransport::window(&url, Duration::from_secs(5)).unwrap();
    let mut planner = Planner::shared(socket, false);
    let task = Task::new("向下翻页", Mode::Review).unwrap().with_visual(false, true);
    let gate = Gate::default();
    assert_eq!(
        planner.decide(&task, &[], None, &gate).unwrap(),
        Next::Gesture(Gesture::Key("pagedown"), "翻页".into())
    );
    assert!(planner.supports_gestures());
    assert!(planner.supports_recovery());
    assert!(gate.waiting());
}

fn proposal(version: &str) {
    use freefall_windows::{
        agent::{Mode, Next, Planner, Task},
        desktop::{Action, Control, Gate, Kind},
    };
    let Some((_b, url)) = start_brain(Some(version)) else {
        return;
    };
    let socket = WsTransport::window(&url, Duration::from_secs(5)).unwrap();
    let mut planner = Planner::shared(socket, false);
    let task = Task::new("填入模型结果", Mode::Review).unwrap();
    let controls = [Control {
        name: "标题".into(),
        id: "".into(),
        kind: Kind::Field,
        bounds: [0, 0, 2, 3],
    }];
    let gate = Gate::default();
    assert_eq!(
        planner.decide(&task, &controls, None, &gate).unwrap(),
        Next::Act(Action::Fill {
            field: "标题".into(),
            value: "模型结果".into()
        })
    );
    assert!(gate.waiting());
}
