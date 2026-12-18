//! Private writing service. The parent owns exactly one child handle and two
//! anonymous pipes. No listener, shell, environment key or user-supplied URL.
use serde::{Deserialize, Serialize};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::AtomicBool;
use std::sync::mpsc::{self, Receiver, SyncSender};
use std::time::{Duration, Instant};

#[derive(Clone, Copy, PartialEq, Eq, Debug, Serialize, Deserialize)]
pub enum Provider {
    DeepSeek,
    OpenAI,
    Qwen,
    Doubao,
    OpenRouter,
    Ollama,
    LmStudio,
    Existing,
    Sample,
    ChatGPT,
}

pub const PROVIDERS: [Provider; 10] = [
    Provider::ChatGPT,
    Provider::OpenAI,
    Provider::DeepSeek,
    Provider::Qwen,
    Provider::Doubao,
    Provider::OpenRouter,
    Provider::Ollama,
    Provider::LmStudio,
    Provider::Existing,
    Provider::Sample,
];

impl Provider {
    pub fn label(self) -> &'static str {
        match self {
            Self::ChatGPT => "ChatGPT",
            Self::OpenAI => "OpenAI",
            Self::DeepSeek => "DeepSeek",
            Self::Qwen => "Qwen",
            Self::Doubao => "Doubao",
            Self::OpenRouter => "OpenRouter",
            Self::Ollama => "Ollama",
            Self::LmStudio => "LM Studio",
            Self::Existing => "Skydiving · 8765",
            Self::Sample => "Offline demo",
        }
    }
    pub fn model(self) -> &'static str {
        match self {
            Self::OpenAI => "gpt-6-luna",
            Self::DeepSeek => "deepseek-flash",
            Self::Qwen => "qwen-vl-plus",
            Self::Doubao => "doubao-1.5-vision-pro-32k",
            Self::OpenRouter => "google/gemini-3.1-flash-lite",
            Self::Ollama => "qwen2.5vl:7b",
            Self::LmStudio => "local-model",
            _ => "",
        }
    }
    pub fn cloud(self) -> bool {
        matches!(
            self,
            Self::OpenAI | Self::DeepSeek | Self::Qwen | Self::Doubao | Self::OpenRouter
        )
    }
    pub fn endpoint(self) -> Option<(&'static str, u16, &'static str)> {
        Some(match self {
            Self::OpenAI => ("api.openai.com", 443, "/v1/chat/completions"),
            Self::DeepSeek => ("api.deepseek.com", 443, "/chat/completions"),
            Self::Qwen => ("dashscope.aliyuncs.com", 443, "/compatible-mode/v1/chat/completions"),
            Self::Doubao => ("ark.cn-beijing.volces.com", 443, "/api/v3/chat/completions"),
            Self::OpenRouter => ("openrouter.ai", 443, "/api/v1/chat/completions"),
            Self::Ollama => ("127.0.0.1", 11434, "/v1/chat/completions"),
            Self::LmStudio => ("127.0.0.1", 1234, "/v1/chat/completions"),
            _ => return None,
        })
    }
    pub fn valid_model(self, model: &str) -> bool {
        if self.endpoint().is_none() {
            return model.is_empty();
        }
        (1..=128).contains(&model.len())
            && model
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"._-/:@+".contains(&b))
            && !model.contains("://")
            && !model.starts_with("sk-")
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Problem {
    Model,
    Key,
    Network,
    Access,
    Limit,
    Incomplete,
    Local,
    Failed,
    Busy,
    Invalid,
    Stopped,
}

/// Never derive Debug or persist this pipe message.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Setup {
    pub provider: Provider,
    pub model: String,
    pub key: String,
}

impl Setup {
    pub fn validate(&self) -> Result<(), Problem> {
        if !self.provider.valid_model(&self.model) || (!self.key.is_empty() && self.key == self.model) {
            return Err(Problem::Model);
        }
        if self.provider.cloud() {
            if !(1..=1024).contains(&self.key.len()) || !self.key.bytes().all(|b| b.is_ascii_graphic()) {
                return Err(Problem::Key);
            }
        } else if !self.key.is_empty() {
            return Err(Problem::Key);
        }
        Ok(())
    }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    id: u64,
    instruction: String,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Reply {
    id: u64,
    result: Result<String, Problem>,
}

fn valid_request(s: &str) -> bool {
    !s.trim().is_empty() && s.chars().count() <= 2000 && !s.chars().any(|c| c.is_control())
}

fn checked_body(text: &str) -> Result<String, Problem> {
    let text = text.replace("\r\n", "\n");
    if text.trim().is_empty()
        || text.chars().count() > 8000
        || text.chars().any(|c| c.is_control() && !matches!(c, '\n' | '\t'))
    {
        return Err(Problem::Incomplete);
    }
    Ok(text.trim().to_owned())
}

#[cfg(any(windows, test))]
pub(crate) fn payload(setup: &Setup, instruction: &str) -> Vec<u8> {
    use serde_json::json;
    // Same text-only contract as Session.compose in server/session.py.
    let system = concat!(
        "Write only the requested document body in the user's language. ",
        "No preamble, markdown fences or descriptions of actions. ",
        "Never operate apps or claim to have saved or sent anything. ",
        "Use placeholders for missing facts. Keep it concise, under 3000 characters."
    );
    let mut body = json!({"model":setup.model,"stream":false,"max_tokens":4096,
        "messages":[{"role":"system","content":system},{"role":"user","content":instruction}]});
    if setup.provider == Provider::DeepSeek {
        body["thinking"] = json!({"type":"disabled"});
    }
    body.to_string().into_bytes()
}

#[cfg(any(windows, test))]
pub(crate) fn response(status: u32, data: &[u8]) -> Result<String, Problem> {
    match status {
        200 => {}
        401 | 403 => return Err(Problem::Access),
        402 | 429 => return Err(Problem::Limit),
        400 | 404 | 422 => return Err(Problem::Model),
        _ => return Err(Problem::Network),
    }
    let obj: serde_json::Value = serde_json::from_slice(data).map_err(|_| Problem::Incomplete)?;
    let choice = &obj["choices"][0];
    let message = &choice["message"];
    if !obj["error"].is_null()
        || choice["finish_reason"] != "stop"
        || !message["tool_calls"].is_null()
        || !message["function_call"].is_null()
        || !message["refusal"].is_null()
    {
        return Err(Problem::Incomplete);
    }
    checked_body(message["content"].as_str().ok_or(Problem::Incomplete)?)
}

fn draft(setup: &Setup, instruction: &str) -> Result<String, Problem> {
    if !valid_request(instruction) {
        return Err(Problem::Invalid);
    }
    match setup.provider {
        Provider::Sample => Ok(format!(
            "【离线示例 · Offline demo】\n{instruction}\n\n[日期 / Date]    [地点 / Place]"
        )),
        Provider::Existing => {
            use freefall_client_core::{protocol::DEFAULT_BRAIN_URL, transport::WsTransport};
            let mut socket =
                WsTransport::connect(DEFAULT_BRAIN_URL, Duration::from_secs(4)).map_err(|_| Problem::Local)?;
            crate::writing::compose_until(&mut socket, instruction, &AtomicBool::new(false), true)
                .map_err(|_| Problem::Local)
        }
        #[cfg(windows)]
        _ => crate::service_http::post(setup, instruction),
        #[cfg(not(windows))]
        _ => Err(Problem::Network),
    }
}

fn read_frame<T: serde::de::DeserializeOwned>(input: &mut impl BufRead) -> io::Result<T> {
    let mut line = Vec::new();
    input.take(65537).read_until(b'\n', &mut line)?;
    if line.len() > 65536 || line.last() != Some(&b'\n') {
        return Err(io::Error::from(io::ErrorKind::InvalidData));
    }
    serde_json::from_slice(&line).map_err(|_| io::Error::from(io::ErrorKind::InvalidData))
}
fn write_frame(output: &mut impl Write, value: &impl Serialize) -> io::Result<()> {
    serde_json::to_writer(&mut *output, value)?;
    output.write_all(b"\n")?;
    output.flush()
}

// Replies are either a validated body or a fixed error code. Never echo an
// upstream error, endpoint response or credential to stderr or the window.
pub fn serve(mut input: impl BufRead, mut output: impl Write) -> io::Result<()> {
    let setup: Setup = read_frame(&mut input)?;
    let ready = setup.validate();
    write_frame(
        &mut output,
        &Reply {
            id: 0,
            result: ready.map(|_| "writer-v1".to_owned()),
        },
    )?;
    if ready.is_err() {
        return Ok(());
    }
    let mut expected = 1;
    while let Ok(request) = read_frame::<Request>(&mut input) {
        if request.id != expected {
            break;
        }
        expected += 1;
        let result = draft(&setup, &request.instruction).and_then(|body| checked_body(&body));
        write_frame(&mut output, &Reply { id: request.id, result })?;
    }
    Ok(())
}

#[derive(Debug, PartialEq, Eq)]
pub enum Event {
    Ready,
    Draft(Result<String, Problem>),
}

pub struct Service {
    child: Child,
    tx: SyncSender<Request>,
    rx: Receiver<Reply>,
    waiting: Option<(u64, Instant)>,
    last: u64,
}

impl Service {
    pub fn start(setup: Setup) -> Result<Self, Problem> {
        setup.validate()?;
        let exe = std::env::current_exe().map_err(|_| Problem::Failed)?;
        let mut command = if setup.provider == Provider::ChatGPT {
            let mut cmd = crate::portable::command(true, "freefall.server.portable").map_err(|_| Problem::Local)?;
            cmd.arg("writer");
            cmd
        } else {
            let mut cmd = Command::new(exe);
            cmd.arg("--writing-service");
            cmd
        };
        command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            command.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
        }
        let mut child = command.spawn().map_err(|_| Problem::Failed)?;
        let mut to = child.stdin.take().expect("piped stdin");
        let mut from = BufReader::new(child.stdout.take().expect("piped stdout"));
        let (tx, jobs) = mpsc::sync_channel::<Request>(1);
        let (replies, rx) = mpsc::sync_channel(1);
        let service = Self {
            child,
            tx,
            rx,
            waiting: Some((0, Instant::now())),
            last: 0,
        };
        std::thread::Builder::new()
            .name("writing-pipe".into())
            .spawn(move || {
                let exchange =
                    |from: &mut BufReader<_>| read_frame::<Reply>(from).is_ok_and(|r| replies.send(r).is_ok());
                if write_frame(&mut to, &setup).is_err() || !exchange(&mut from) {
                    return;
                }
                drop(setup);
                for job in jobs {
                    if write_frame(&mut to, &job).is_err() || !exchange(&mut from) {
                        break;
                    }
                }
            })
            .map_err(|_| Problem::Failed)?;
        Ok(service)
    }
    pub fn ready(&self) -> bool {
        self.waiting.is_none()
    }
    pub fn request(&mut self, instruction: String) -> Result<(), Problem> {
        if !self.ready() {
            return Err(Problem::Busy);
        }
        if !valid_request(&instruction) {
            return Err(Problem::Invalid);
        }
        self.last += 1;
        self.tx
            .try_send(Request {
                id: self.last,
                instruction,
            })
            .map_err(|_| Problem::Stopped)?;
        self.waiting = Some((self.last, Instant::now()));
        Ok(())
    }
    pub fn poll(&mut self) -> Result<Option<Event>, Problem> {
        if self.child.try_wait().map_err(|_| Problem::Stopped)?.is_some() {
            return Err(Problem::Stopped);
        }
        let Some((expected, since)) = self.waiting else {
            return Ok(None);
        };
        if since.elapsed() > Duration::from_secs(if expected == 0 { 12 } else { 58 }) {
            return Err(Problem::Stopped);
        }
        let reply = match self.rx.try_recv() {
            Ok(r) if r.id == expected => r,
            Err(mpsc::TryRecvError::Empty) => return Ok(None),
            _ => return Err(Problem::Stopped),
        };
        self.waiting = None;
        if expected == 0 {
            if reply.result? != "writer-v1" {
                return Err(Problem::Failed);
            }
            return Ok(Some(Event::Ready));
        }
        Ok(Some(Event::Draft(reply.result.and_then(|s| checked_body(&s)))))
    }
}

impl Drop for Service {
    fn drop(&mut self) {
        // Never identify a process by port, name or a stored PID.
        if matches!(self.child.try_wait(), Ok(None)) {
            let _ = self.child.kill();
        }
        let _ = self.child.wait();
    }
}

pub fn offline_probe() -> Result<(), Problem> {
    let mut service = Service::start(Setup {
        provider: Provider::Sample,
        model: String::new(),
        key: String::new(),
    })?;
    let wait = |s: &mut Service| loop {
        if let Some(ev) = s.poll()? {
            break Ok::<_, Problem>(ev);
        }
        std::thread::sleep(Duration::from_millis(15));
    };
    if service.request("too early".into()) != Err(Problem::Busy) || wait(&mut service)? != Event::Ready {
        return Err(Problem::Failed);
    }
    for prompt in ["第一条 🌱", "第二条 hello"] {
        service.request(prompt.into())?;
        if service.request("duplicate".into()) != Err(Problem::Busy) {
            return Err(Problem::Failed);
        }
        let Event::Draft(Ok(text)) = wait(&mut service)? else {
            return Err(Problem::Failed);
        };
        if !text.contains(prompt) || !text.starts_with("【离线示例") {
            return Err(Problem::Failed);
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn setup(provider: Provider) -> Setup {
        Setup {
            provider,
            model: provider.model().into(),
            key: if provider.cloud() {
                "synthetic-token".into()
            } else {
                String::new()
            },
        }
    }
    #[test]
    fn no_custom_hosts_or_cross_provider_keys() {
        for provider in PROVIDERS {
            let mut config = setup(provider);
            assert!(config.validate().is_ok());
            config.key = if provider.cloud() {
                String::new()
            } else {
                "synthetic".into()
            };
            assert_eq!(config.validate(), Err(Problem::Key));
            config.key = "x\r\nY: value".into();
            assert_eq!(config.validate(), Err(Problem::Key));
            assert!(!provider.valid_model("https://example.invalid"));
            if let Some((host, port, _)) = provider.endpoint() {
                assert_eq!(provider.cloud(), port == 443);
                assert_eq!(!provider.cloud(), host == "127.0.0.1");
            }
        }
    }
    #[test]
    fn fixed_payload_contains_only_request_and_text_prompt() {
        let config = setup(Provider::DeepSeek);
        let data = payload(&config, "写个通知");
        assert!(!String::from_utf8_lossy(&data).contains("synthetic-token"));
        let j: serde_json::Value = serde_json::from_slice(&data).unwrap();
        assert_eq!(j["messages"][1], json!({"role":"user","content":"写个通知"}));
        assert_eq!(j["messages"].as_array().unwrap().len(), 2);
        assert!(j["tools"].is_null());
        assert_eq!(j["stream"], false);
    }
    #[test]
    fn never_surface_errors_partial_or_tool_output() {
        let mock = |reason: &str, content: &str| {
            json!({"choices":[{"finish_reason":reason,"message":{"content":content}}]}).to_string()
        };
        assert_eq!(
            response(200, mock("stop", "测试\r\nclick 1 2").as_bytes()).unwrap(),
            "测试\nclick 1 2"
        );
        for (reason, body) in [
            ("length", "partial"),
            ("tool_calls", "do"),
            ("stop", "\u{1b}test"),
            ("stop", " "),
            ("stop", &"x".repeat(8001)),
        ] {
            assert_eq!(response(200, mock(reason, body).as_bytes()), Err(Problem::Incomplete));
        }
        assert_eq!(
            response(
                200,
                br#"{"choices":[{"finish_reason":"stop","message":{"content":"hello","tool_calls":[{}]}}]}"#
            ),
            Err(Problem::Incomplete)
        );
        for (status, error) in [
            (302, Problem::Network),
            (401, Problem::Access),
            (404, Problem::Model),
            (429, Problem::Limit),
        ] {
            assert_eq!(response(status, b"private upstream exception"), Err(error));
        }
    }
    #[test]
    fn malformed_setup_and_duplicate_ids_cannot_run() {
        let mut wrong = setup(Provider::DeepSeek);
        wrong.model.clone_from(&wrong.key);
        assert_eq!(wrong.validate(), Err(Problem::Model));
        let mut buf = Vec::new();
        let mut out = Vec::new();
        write_frame(&mut buf, &setup(Provider::Sample)).unwrap();
        for _ in 0..2 {
            write_frame(
                &mut buf,
                &Request {
                    id: 1,
                    instruction: "试写".into(),
                },
            )
            .unwrap();
        }
        serve(buf.as_slice(), &mut out).unwrap();
        assert_eq!(out.split(|b| *b == 10).count(), 3); // ready + one reply
        let bad = b"{\"provider\":\"Sample\",\"key\":\"private\",\"model\":\"\"}\n";
        out.clear();
        serve(&bad[..], &mut out).unwrap();
        assert!(!String::from_utf8_lossy(&out).contains("private"));
        assert_eq!(
            read_frame::<Reply>(&mut out.as_slice()).unwrap().result,
            Err(Problem::Key)
        );
        assert!(read_frame::<Setup>(&mut vec![b'x'; 65539].as_slice()).is_err());
    }
}
