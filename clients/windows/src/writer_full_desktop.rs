//! Full-desktop /v1/session runner for the Windows GUI (Mac parity).
//! Reuses `freefall_client_core::session::Client`, `win::capture`, `win::input`,
//! `win::desktop_ops`, and the global `Esc×2` / user-takeover `Monitor`.
use super::*;
use freefall_client_core::privacy::CaptureScope;
use freefall_client_core::protocol::{BrainEvent, DEFAULT_BRAIN_URL, Mode as WireMode};
use freefall_client_core::safety::Decision;
use freefall_client_core::session::{Client, ClientConfig};
use freefall_client_core::transport::{Transport, WsTransport};
use freefall_windows::desktop::tiling::{self, OverlayAction};
use freefall_windows::portable::SessionWorker;
use freefall_windows::win::{self, monitor::Monitor};

impl Request {
    pub(super) fn run_full_desktop(&mut self, setup: Setup, goal: &str, mode: Mode) -> Outcome {
        if !self.gate.waiting() {
            return Err(Issue::Stale);
        }
        let wire_mode = if mode == Mode::Guide {
            WireMode::Guide
        } else {
            WireMode::Drive
        };
        let label = if wire_mode == WireMode::Guide {
            tr("正在启动全桌面指引会话…", "Starting full-desktop guide session…")
        } else {
            tr("正在启动全桌面接管会话…", "Starting full-desktop session…")
        };
        self.events.send(Event::Progress(label.into())).map_err(|_| Issue::Stale)?;
        if setup.provider == Provider::Existing {
            let transport = WsTransport::connect(DEFAULT_BRAIN_URL, Duration::from_secs(5))
                .map_err(|_| Issue::Model)?;
            self.drive_full_desktop(transport, goal, wire_mode)
        } else {
            let transport = SessionWorker::start_desktop(&setup, true)?;
            self.drive_full_desktop(transport, goal, wire_mode)
        }
    }

    fn drive_full_desktop<T: Transport>(&mut self, transport: T, goal: &str, wire_mode: WireMode) -> Outcome {
        let backends = win::backends(None).map_err(|_| Issue::NoFrame)?;
        let monitor = Monitor::start().map_err(|_| Issue::Unavailable)?;
        let mut cfg = ClientConfig::new("freefall-windows/gui");
        cfg.mode = wire_mode;
        cfg.scope = CaptureScope::FullScreen { display: 1 };
        cfg.drive_consent = wire_mode == WireMode::Drive;
        cfg.confirmations = Some(!self.auto_actions && !self.full_authority);
        cfg.full_authority = Some(wire_mode == WireMode::Drive && self.full_authority);
        cfg.app_notes = Some(false);
        cfg.drag_path = true;
        cfg.window_tile = true;
        cfg.open_app = true;
        // Full-desktop mode folds to the floating pill; avoid blocking on the
        // single-window reply panel and let the model ask via `say`.
        cfg.task_questions = false;
        cfg.draw_overlay = true;

        let mut client = Client::new(cfg, transport, backends);
        client.set_user_monitor(Box::new(move || monitor.drain()));

        let (_, unused_rx) = mpsc::channel();
        let reply = std::mem::replace(&mut self.reply, unused_rx);
        let confirm_events = self.events.clone();
        let confirm_gate = self.gate.clone();
        let full_auth = wire_mode == WireMode::Drive && self.full_authority;
        client.set_confirm_handler(move |req| {
            if !confirm_gate.waiting() {
                return false;
            }
            if full_auth {
                return true;
            }
            let prompt = format!(
                "{}\n\n{}\n\n{}",
                tr("全桌面操作确认", "Desktop action confirmation"),
                req.summary,
                tr("允许执行吗？", "Allow this action?")
            );
            if confirm_events.send(Event::Preview(prompt)).is_err() {
                return false;
            }
            let secs = if req.countdown_s.is_finite() {
                req.countdown_s.clamp(5.0, 60.0)
            } else {
                60.0
            };
            let timeout = Duration::from_secs_f64(secs);
            reply.recv_timeout(timeout) == Ok(true) && confirm_gate.waiting()
        });

        let draw_events = self.events.clone();
        client.set_draw_handler(move |cmd, mapping| {
            let (region, frame) = mapping.map_or(([0.0; 4], [0, 0]), |m| (m.region, m.frame));
            let Some(action) = tiling::parse_overlay_command(&cmd.line, region, frame) else {
                return;
            };
            match action {
                OverlayAction::Clear => {
                    let _ = draw_events.send(Event::ClearMark);
                }
                OverlayAction::Mark { rect, label } => {
                    let _ = draw_events.send(Event::Mark(rect, label));
                }
                OverlayAction::Answer(text) => {
                    let _ = draw_events.send(Event::Report(format!(
                        "{}\r\n{}",
                        tr("回答", "Answer"),
                        text.replace("\r\n", "\n").replace('\n', "\r\n")
                    )));
                }
            }
        });

        client.start(Duration::from_secs(15)).map_err(|_| Issue::Model)?;
        let _ = client.capture_once().map_err(|_| Issue::NoFrame)?;
        client.send_text(goal).map_err(|_| Issue::Model)?;

        let started = Instant::now();
        let mut last_frame = Instant::now();
        let mut last_beat = Instant::now();
        let mut need_frame = false;
        let mut step_count = 0usize;
        let mut last_say = String::new();

        let outcome = loop {
            if !self.gate.waiting() {
                break Err(Issue::Stale);
            }
            if started.elapsed() > session::SESSION_DURATION {
                break Err(Issue::Timeout);
            }
            match client.poll_user() {
                Ok(Decision::Ignore) => {}
                Ok(Decision::Interrupt) => {
                    let _ = self.events.send(Event::Progress(
                        tr("检测到鼠标/键盘接管，已暂停。", "User input detected. Stopped.").into(),
                    ));
                    break Err(Issue::Stale);
                }
                Ok(Decision::KillAll) => {
                    let _ = self.events.send(Event::Progress(
                        tr("已按双击 Esc 紧急停止。", "Stopped by Esc twice.").into(),
                    ));
                    break Err(Issue::Stale);
                }
                Err(_) => break Err(Issue::Stale),
            }
            if client.stopped() {
                break Err(Issue::Stale);
            }
            if need_frame || last_frame.elapsed() >= Duration::from_millis(500) {
                need_frame = false;
                last_frame = Instant::now();
                let _ = client.capture_once();
            }
            if last_beat.elapsed() >= Duration::from_secs(4) {
                last_beat = Instant::now();
                let _ = self.events.send(Event::Progress(
                    tr("全桌面会话运行中，按双击 Esc 或点停止中断…", "Desktop session running. Esc twice or Stop to cancel…")
                        .into(),
                ));
            }
            let event = match client.pump(Duration::from_millis(25)) {
                Ok(Some(e)) => e,
                Ok(None) => continue,
                Err(_) => break Err(Issue::Model),
            };
            match event {
                BrainEvent::Label(l) => {
                    last_beat = Instant::now();
                    let _ = self.events.send(Event::Progress(l.label));
                }
                BrainEvent::Say(s) => {
                    last_beat = Instant::now();
                    last_say = s.text.clone();
                    let _ = self.events.send(Event::Report(format!(
                        "{}\r\n{}",
                        tr("模型回复", "Model reply"),
                        s.text.replace("\r\n", "\n").replace('\n', "\r\n")
                    )));
                }
                BrainEvent::Commands(cmds) => {
                    last_beat = Instant::now();
                    step_count += cmds.cmds.len();
                    for cmd in &cmds.cmds {
                        let _ = self.events.send(Event::Receipt(format!("{step_count}. {}", cmd.line)));
                    }
                    need_frame = true;
                }
                BrainEvent::Error(e) => {
                    let _ = self.events.send(Event::Report(format!("{}: {}", e.code, e.message)));
                }
                BrainEvent::TaskUpdated(t) => {
                    match t.state.as_str() {
                        "done" => {
                            let cleaned = last_say.replace(['\r', '\n'], " ");
                            let cleaned = cleaned.trim();
                            let msg = if !cleaned.is_empty() {
                                cleaned.to_owned()
                            } else {
                                tr("全桌面任务已完成，请核对结果。", "Desktop task completed. Check the result.").into()
                            };
                            break Ok(msg);
                        }
                        "stopped" | "cancelled" => break Err(Issue::Stale),
                        "failed" | "unverified" => break Err(Issue::Unconfirmed),
                        _ => {}
                    }
                }
                _ => {}
            }
        };

        let _ = client.release_input();
        let _ = self.events.send(Event::ClearMark);
        outcome
    }
}
