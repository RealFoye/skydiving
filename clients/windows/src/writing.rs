//! Windows writing preview. A dedicated text-only socket has no capture,
//! input backend, task pump or way to interpret the draft as commands.

use std::io;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use freefall_client_core::protocol::{
    BrainEvent, DEFAULT_BRAIN_URL, Envelope, InputNack, Mode, NackScope, SessionCreate, WritingRequest, WritingResult,
    encode, ev,
};
use freefall_client_core::transport::{Incoming, Transport, WsTransport};

static REQUEST: AtomicU64 = AtomicU64::new(1);

fn next(
    socket: &mut impl Transport,
    deadline: Instant,
    cancelled: &AtomicBool,
    session: Option<&str>,
) -> Result<BrainEvent, String> {
    loop {
        if cancelled.load(Ordering::Acquire) {
            return Err("已停止起草。".into());
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err("起草超时，未保存。".into());
        }
        match socket.recv(remaining.min(Duration::from_millis(100)))? {
            Some(Incoming::Text(raw)) => {
                if let Some(expected) = session {
                    let env: Envelope = serde_json::from_str(&raw).map_err(|_| "无法读取模型回复。")?;
                    if env.session.as_deref() != Some(expected) {
                        return Err("会话不匹配，未保存。".into());
                    }
                }
                let event = BrainEvent::parse(&raw).map_err(|_| "无法读取模型回复。")?;
                if !matches!(event, BrainEvent::Label(_)) {
                    return Ok(event);
                }
            }
            None => continue,
            _ => return Err("起草会话已中断。".into()),
        }
    }
}

fn printable(s: &str) -> bool {
    !s.trim().is_empty() && s.chars().all(|c| !c.is_control() || matches!(c, '\n' | '\t'))
}

/// One request per connection. The caller owns the review and output path.
pub fn compose(mut socket: impl Transport, instruction: &str) -> Result<String, String> {
    compose_until(&mut socket, instruction, &AtomicBool::new(false), false)
}

/// GUI jobs each own a fresh socket. Stop polling quickly, ask the server to
/// cancel its one active turn and never feed late results into the editor.
pub fn compose_until(
    socket: &mut impl Transport,
    instruction: &str,
    cancelled: &AtomicBool,
    require_model: bool,
) -> Result<String, String> {
    if !printable(instruction) || instruction.chars().count() > 2000 {
        return Err("请输入不超过 2000 字的写作要求。".into());
    }
    if cancelled.load(Ordering::Acquire) {
        return Err("已停止起草。".into());
    }
    let create = SessionCreate {
        client: crate::CLIENT_NAME.into(),
        platform: Some("windows".into()),
        displays: vec![],
        modes: vec![Mode::DryRun],
        mode: Mode::DryRun,
        input_backend: "dry-run".into(),
        target_app: None,
        capabilities: vec!["writing.draft".into()],
        drive_consent: None,
        capture: None,
        confirmations: None,
        full_authority: None,
        app_notes: None,
    };
    socket.send_text(encode(ev::SESSION_CREATE, None, 0.0, 1, &create))?;
    let session = match next(socket, Instant::now() + Duration::from_secs(5), cancelled, None)? {
        BrainEvent::SessionCreated(ref c)
            if require_model
                && c.provider
                    .as_deref()
                    .is_none_or(|p| p.is_empty() || p.split(':').next() == Some("fake")) =>
        {
            return Err("演示服务不能起草正文，请配置文字模型。".into());
        }
        BrainEvent::SessionCreated(c) if c.writing_draft && !c.session.is_empty() => c.session,
        _ => return Err("服务不支持起草，写作要求未发送。".into()),
    };
    if cancelled.load(Ordering::Acquire) {
        return Err("已停止起草。".into());
    }
    let request = WritingRequest {
        request_id: format!("draft-{}", REQUEST.fetch_add(1, Ordering::Relaxed)),
        instruction: instruction.into(),
    };
    socket.send_text(encode(ev::WRITING_REQUEST, Some(&session), 0.0, 2, &request))?;
    let reply = next(
        socket,
        Instant::now() + Duration::from_secs(50),
        cancelled,
        Some(&session),
    );
    if cancelled.load(Ordering::Acquire) || reply.is_err() {
        let stop = InputNack {
            scope: NackScope::Escape,
            cmd_ids: vec![],
            released: vec![],
        };
        let _ = socket.send_text(encode(ev::INPUT_NACK, Some(&session), 0.0, 3, &stop));
        if cancelled.load(Ordering::Acquire) {
            return Err("已停止起草。".into());
        }
    }
    match reply? {
        BrainEvent::Writing(WritingResult::Draft { request_id, text }) if request_id == request.request_id => {
            let body = text.replace("\r\n", "\n");
            if printable(&body) && body.chars().count() <= 8000 {
                return Ok(body);
            }
            Err("正文为空、过长或含不可显示字符。".into())
        }
        _ => Err("没有收到本次起草的有效正文，未保存。".into()),
    }
}

fn save(path: &Path, body: &str, confirmation: &str) -> io::Result<bool> {
    if confirmation.trim() != "保存" {
        return Ok(false);
    }
    crate::document::write_verified(path, body).map_err(|_| io::Error::other("无法确认新文件"))?;
    Ok(true)
}

pub fn run() -> Result<(), String> {
    let line = || {
        let mut input = String::new();
        io::stdin().read_line(&mut input).map_err(|_| "无法读取输入。")?;
        Ok::<_, String>(input.trim().to_owned())
    };
    println!("Skydiving · 写作预览。只将本次要求交给本机服务配置的模型，可能使用云端并产生费用。");
    println!("输入一行写作要求后按回车，同意发送。直接回车退出。此流程不采集屏幕和声音。");
    let instruction = line()?;
    if instruction.is_empty() {
        return Ok(());
    }
    let socket = WsTransport::connect(DEFAULT_BRAIN_URL, Duration::from_secs(5))?;
    let body = compose(socket, &instruction)?;
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_err(|_| "请检查系统时间。")?
        .as_millis();
    let name = format!("Skydiving-{stamp}.txt");
    println!("\n{body}\n");
    println!("以上为模型生成的正文。输入“保存”将在当前目录新建 {name}，其他输入均取消。");
    let saved = save(Path::new(&name), &body, &line()?).map_err(|_| "未能确认写入，请检查当前目录，未自动重试。")?;
    if saved {
        println!("已保存并核对 {name}。");
    } else {
        println!("已取消，未创建文件。");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use freefall_client_core::transport::mem_pair;

    #[test]
    fn unsupported_server_never_gets_the_prompt() {
        let (client, mut server) = mem_pair();
        server
            .send_text(r#"{"type":"session.created","data":{"session":"s","brain":"old"}}"#.into())
            .unwrap();
        assert!(compose(client, "虚构通知").is_err());
        let Some(Incoming::Text(create)) = server.recv(Duration::ZERO).unwrap() else {
            panic!()
        };
        assert!(create.contains("writing.draft") && !create.contains("虚构通知"));
        assert_eq!(server.recv(Duration::ZERO).unwrap(), Some(Incoming::Closed));
    }

    #[test]
    fn replies_must_match_the_current_request_and_session_and_contain_only_text() {
        use serde_json::json;
        for (session, stale, body, kind, ok) in [
            ("s", false, "新建\r\nclick 10 20", ev::WRITING_RESULT, true),
            ("other", false, "wrong session", ev::WRITING_RESULT, false),
            ("s", true, "late", ev::WRITING_RESULT, false),
            ("s", false, "bad\u{001b}[31m", ev::WRITING_RESULT, false),
            ("s", false, "text", ev::COMMANDS, false),
            ("s", false, "   ", ev::WRITING_RESULT, false),
            ("s", false, &"长".repeat(8001), ev::WRITING_RESULT, false),
        ] {
            let (mut client, mut server) = mem_pair();
            std::thread::scope(|scope| {
                let job = scope.spawn(|| compose_until(&mut client, "只发送写作要求", &AtomicBool::new(false), true));
                let Some(Incoming::Text(hello)) = server.recv(Duration::from_secs(2)).unwrap() else {
                    panic!("missing handshake")
                };
                let create: Envelope = serde_json::from_str(&hello).unwrap();
                assert_eq!(create.data["capabilities"], json!(["writing.draft"]));
                assert_eq!(create.data["displays"], json!([]));
                assert_eq!(create.data["input_backend"], "dry-run");
                assert!(!hello.contains("只发送写作要求"));
                server.send_text(r#"{"type":"session.created","data":{"session":"s","brain":"new","provider":"local","writing_draft":true}}"#.into()).unwrap();
                let Some(Incoming::Text(prompt)) = server.recv(Duration::from_secs(2)).unwrap() else {
                    panic!("missing prompt")
                };
                let sent: Envelope = serde_json::from_str(&prompt).unwrap();
                assert_eq!(sent.kind, ev::WRITING_REQUEST);
                assert_eq!(sent.session.as_deref(), Some("s"));
                let id = sent.data["request_id"].as_str().unwrap();
                assert_eq!(sent.data, json!({"request_id": id, "instruction": "只发送写作要求"}));
                let data = if kind == ev::COMMANDS {
                    json!({"cmds":[]})
                } else {
                    json!({"request_id": if stale { "old" } else { id }, "text":body})
                };
                server.send_text(encode(kind, Some(session), 0.0, 1, &data)).unwrap();
                let result = job.join().unwrap();
                if ok {
                    assert_eq!(result.unwrap(), "新建\nclick 10 20");
                } else {
                    assert!(result.is_err());
                }
            });
        }
    }

    #[test]
    fn stopping_a_pending_request_sends_escape_without_taking_a_late_draft() {
        let (mut client, mut server) = mem_pair();
        let stop = AtomicBool::new(false);
        std::thread::scope(|scope| {
            let job = scope.spawn(|| compose_until(&mut client, "写一份通知", &stop, true));
            assert!(matches!(
                server.recv(Duration::from_secs(2)).unwrap(),
                Some(Incoming::Text(_))
            ));
            server.send_text(r#"{"type":"session.created","data":{"session":"s","brain":"new","provider":"local","writing_draft":true}}"#.into()).unwrap();
            let Some(Incoming::Text(prompt)) = server.recv(Duration::from_secs(2)).unwrap() else {
                panic!("missing prompt")
            };
            assert!(prompt.contains("writing.request"));
            stop.store(true, Ordering::Release);
            let Some(Incoming::Text(cancel)) = server.recv(Duration::from_secs(2)).unwrap() else {
                panic!("did not stop")
            };
            assert!(cancel.contains("computer.input.nack") && cancel.contains("escape"));
            assert!(job.join().unwrap().is_err());
        });
    }

    #[test]
    fn demo_is_rejected_before_sending_in_the_window() {
        let (mut client, mut server) = mem_pair();
        server.send_text(r#"{"type":"session.created","data":{"session":"s","brain":"new","provider":"fake:demo","writing_draft":true}}"#.into()).unwrap();
        assert!(compose_until(&mut client, "只放在本地", &AtomicBool::new(false), true).is_err());
        let Some(Incoming::Text(first)) = server.recv(Duration::ZERO).unwrap() else {
            panic!()
        };
        assert!(!first.contains("只放在本地"));
        assert_eq!(server.recv(Duration::ZERO).unwrap(), None);
    }

    #[test]
    fn review_required_and_no_replace() {
        let path = std::env::temp_dir().join(format!(
            "skydiving-writing-{}-{}.txt",
            std::process::id(),
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos()
        ));
        assert!(!save(&path, "正文", "取消").unwrap());
        assert!(!path.exists());
        let body = "中文\nclick 30 60";
        assert!(save(&path, body, "保存").unwrap());
        assert!(save(&path, "new", "保存").is_err());
        assert_eq!(std::fs::read_to_string(&path).unwrap(), body);
        std::fs::remove_file(path).unwrap();
    }
}
