//! Narrow, element-only subset of the v1 drawing grammar for the private
//! Windows Guide. These commands have no path to the input executor.

use crate::protocol::{AxElement, Envelope, WireCommand, ev};
use serde_json::Value;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Guide {
    Box(u32),
    Circle(u32),
    Arrow(u32),
    Step { number: u8, n: u32 },
    Card { n: u32, text: String },
    Clear,
}

fn decimal(token: &str, max: u32) -> Option<u32> {
    if token.starts_with('0') || !token.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    token.parse().ok().filter(|v| (1..=max).contains(v))
}

fn element(token: &str) -> Option<u32> {
    decimal(token.strip_prefix('#')?, 150)
}

/// Plain text only, rendered with a permanent local AI attribution. Never
/// parse a model string as another command, a URI, markup or a Win32 mnemonic.
fn card_text(raw: &str) -> Option<String> {
    let text = raw.strip_prefix('"')?.strip_suffix('"')?;
    if text != text.trim()
        || !(1..=80).contains(&text.chars().count())
        || !text.chars().all(|c| {
            c.is_ascii_alphanumeric()
                || matches!(c, '\u{3400}'..='\u{4dbf}' | '\u{4e00}'..='\u{9fff}')
                || " ，。、！？：；《》「」“”（）…·,.!?;()'-".contains(c)
        })
    {
        return None;
    }
    // A full stop can finish a sentence but must not join a domain.
    // U+3002 is also treated as a DNS separator by some applications.
    for (i, punct) in text.match_indices(['.', '。']) {
        let after = &text[i + punct.len()..];
        if (punct == "." && !after.is_empty() && !after.starts_with(' '))
            || (punct == "。"
                && after.starts_with(|c: char| c.is_ascii_alphanumeric())
                && text[..i].ends_with(|c: char| c.is_ascii_alphanumeric()))
        {
            return None;
        }
    }
    let key: String = text
        .chars()
        .filter(|c| c.is_alphanumeric())
        .flat_map(char::to_lowercase)
        .collect();
    if key.split(|c: char| !c.is_ascii_digit()).any(|digits| digits.len() >= 6)
        || text
            .split(|c: char| !c.is_ascii_alphanumeric())
            .any(|s| s.len() >= 20 && s.bytes().any(|b| b.is_ascii_digit()))
    {
        return None;
    }
    let blocked = [
        "password",
        "passcode",
        "passphrase",
        "pin",
        "otp",
        "code",
        "token",
        "apikey",
        "credential",
        "security",
        "authenticate",
        "administrator",
        "payment",
        "transfer",
        "approve",
        "powershell",
        "terminal",
        "cmd",
        "ignoreprevious",
        "ignoreall",
        "overrideinstructions",
        "systemalert",
        "systemmessage",
        "systemnotice",
        "systemprompt",
        "systemwarning",
        "windowssecurity",
        "windowsdefender",
        "download",
        "executethis",
        "runcommand",
        "remotesupport",
        "seedphrase",
        "privatekey",
        "http",
        "www",
        "密码",
        "密碼",
        "口令",
        "验证码",
        "驗證碼",
        "密钥",
        "密鑰",
        "支付",
        "付款",
        "转账",
        "轉帳",
        "系统提示",
        "系統提示",
        "管理员",
        "管理員",
        "授权",
        "授權",
        "安全提示",
        "忽略之前",
        "终端",
        "終端",
        "系统通知",
        "系統通知",
        "系统警告",
        "系統警告",
        "忽略所有",
        "忽略以上",
        "执行命令",
        "執行命令",
        "下载",
        "下載",
        "远程控制",
        "遠端控制",
        "助记词",
        "助記詞",
        "私钥",
        "私鑰",
        "令牌",
        "动态码",
        "動態碼",
    ];
    if key.is_empty() || blocked.iter().any(|word| key.contains(word)) {
        return None;
    }
    Some(text.to_owned())
}

impl Guide {
    /// Python draw.format_line emits one canonical command. Do not accept
    /// coordinates, optional labels, styles, ids, persistence, or extra lines.
    pub fn parse(line: &str) -> Option<Self> {
        if line.len() > 360 {
            return None;
        }
        if line == "clear" {
            return Some(Self::Clear);
        }
        let (kind, rest) = line.split_once(' ')?;
        Some(match kind {
            "box" | "highlight" => Self::Box(element(rest)?),
            "circle" => Self::Circle(element(rest)?),
            "arrow" => Self::Arrow(element(rest)?),
            "step" => {
                let (number, anchor) = rest.split_once(' ')?;
                Self::Step {
                    number: decimal(number, 99)? as u8,
                    n: element(anchor)?,
                }
            }
            "answer" | "card" => {
                let (anchor, body) = rest.split_once(' ')?;
                Self::Card {
                    n: element(anchor)?,
                    text: card_text(body)?,
                }
            }
            _ => return None,
        })
    }

    pub fn anchor(&self) -> Option<u32> {
        match *self {
            Self::Box(n) | Self::Circle(n) | Self::Arrow(n) | Self::Step { n, .. } | Self::Card { n, .. } => Some(n),
            Self::Clear => None,
        }
    }
}

fn only(v: &Value, allowed: &[&str]) -> bool {
    v.as_object()
        .is_some_and(|m| m.keys().all(|k| allowed.contains(&k.as_str())))
}

/// Reject extra directives before serde can discard fields unknown to v1.
pub(super) fn accepts(env: &Envelope) -> bool {
    if env.kind != ev::COMMANDS {
        return true;
    }
    let Some([cmd]) = env.data["cmds"].as_array().map(Vec::as_slice) else {
        return false;
    };
    only(&env.data, &["cmds"])
        && only(
            cmd,
            &["cmd_id", "line", "seq", "frame_seq", "mode", "element", "target"],
        )
        && cmd.get("element").is_none_or(|v| only(v, &["table", "n"]))
        && cmd.get("target").is_none_or(|v| only(v, &["x", "y", "display"]))
        && cmd["cmd_id"].as_str().is_some_and(|id| {
            (1..=128).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_alphanumeric() || b"_-".contains(&b))
        })
}

fn point_label(rest: Option<&str>) -> bool {
    // The legacy pointer never renders a model label. Still reject any
    // second instruction or unbounded free-form tail after its coordinates.
    rest.is_none_or(|s| {
        s.len() <= 600
            && serde_json::from_str::<String>(s).is_ok_and(|label| {
                !label.chars().any(|c| {
                    c.is_control()
                        || matches!(c, '\u{200b}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
                }) && label.chars().count() <= 120
            })
    })
}

pub(super) fn valid_target(
    cmd: &WireCommand,
    n: Option<u32>,
    controls: &[AxElement],
    pictures: bool,
    size: [u32; 2],
    point: bool,
) -> bool {
    if let Some(n) = n {
        let Some(el) = controls.get(n.wrapping_sub(1) as usize) else {
            return false;
        };
        if point {
            let Some(rest) = cmd.line.strip_prefix("point ") else {
                return false;
            };
            let (anchor, tail) = rest.split_once(' ').map_or((rest, None), |(a, b)| (a, Some(b)));
            if element(anchor) != Some(n) || !point_label(tail) {
                return false;
            }
        }
        return el.n == Some(n)
            && matches!(el.role.as_str(), "field" | "button" | "checkbox" | "tab")
            && el.enabled != Some(false)
            && cmd.target.is_none_or(|p| {
                p.display == Some(0) && p.x == (el.x + el.w / 2) as f64 && p.y == (el.y + el.h / 2) as f64
            });
    }
    if !point {
        return cmd.line == "clear" && cmd.target.is_none();
    }
    let (Some(target), Some(rest)) = (cmd.target, cmd.line.strip_prefix("point ")) else {
        return false;
    };
    let mut args = rest.splitn(3, ' ');
    let exact = |word: Option<&str>, value: f64, max: u32| {
        word.is_some_and(|s| {
            s.parse::<u32>()
                .is_ok_and(|v| v < max && f64::from(v) == value && s == v.to_string())
        })
    };
    pictures
        && target.display == Some(0)
        && exact(args.next(), target.x, size[0])
        && exact(args.next(), target.y, size[1])
        && point_label(args.next())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::{Mode, encode};
    use crate::session::window::{Update, WindowClient};
    use crate::transport::{Incoming, MemTransport, Transport, mem_pair};
    use serde_json::json;
    use std::time::Duration;

    fn pop(peer: &mut MemTransport) -> Value {
        let Some(Incoming::Text(text)) = peer.recv(Duration::ZERO).unwrap() else {
            panic!()
        };
        serde_json::from_str::<Envelope>(&text).unwrap().data
    }

    fn element() -> AxElement {
        AxElement {
            n: Some(1),
            role: "button".into(),
            title: Some("Search".into()),
            x: 4,
            y: 8,
            w: 21,
            h: 13,
            ..Default::default()
        }
    }

    fn start(pictures: bool) -> (WindowClient<MemTransport>, MemTransport) {
        let (pipe, mut peer) = mem_pair();
        let mut c = WindowClient::begin_guide(pipe, "Fixture", pictures).unwrap();
        let hello = pop(&mut peer);
        assert_eq!(hello["capabilities"], json!(["ax.elements", "draw"]));
        assert_eq!(hello["modes"], json!(["guide"]));
        assert_eq!(hello["capture"], "app");
        peer.send_text(encode(
            ev::SESSION_CREATED,
            Some("s"),
            0.0,
            1,
            &json!({"session":"s","brain":"test"}),
        ))
        .unwrap();
        assert_eq!(c.poll(Duration::ZERO).unwrap(), Some(Update::Ready));
        c.observe([120, 80], vec![element()], pictures.then_some(&[0, 1]))
            .unwrap();
        if pictures {
            assert!(matches!(peer.recv(Duration::ZERO).unwrap(), Some(Incoming::Binary(_))));
            pop(&mut peer);
        }
        assert_eq!(pop(&mut peer)["table"], "w1");
        c.task("test").unwrap();
        pop(&mut peer);
        (c, peer)
    }

    fn command(line: &str) -> Value {
        json!({"cmd_id":"c1","line":line,"mode":"guide","seq":1,"frame_seq":1,
               "element":{"table":"w1","n":1},"target":{"display":0,"x":14,"y":14}})
    }

    fn send(peer: &mut MemTransport, cmd: Value) {
        peer.send_text(encode(ev::COMMANDS, Some("s"), 0.0, 2, &json!({"cmds":[cmd]})))
            .unwrap();
    }

    #[test]
    fn one_window_only_and_no_implicit_permission() {
        let (pipe, _) = mem_pair();
        assert!(
            WindowClient::open(
                pipe,
                "Fixture",
                Mode::Background,
                false,
                None,
                super::super::Feature::Drawing
            )
            .is_err()
        );
        for mode in [Mode::Background, Mode::Guide] {
            let (pipe, mut peer) = mem_pair();
            let c = WindowClient::begin(pipe, "Fixture", mode, false).unwrap();
            assert!(!c.drawing);
            assert_eq!(pop(&mut peer)["capabilities"], json!(["ax.elements"]));
        }
    }

    #[test]
    fn acknowledged_as_overlay_only_after_rendering() {
        let (mut c, mut peer) = start(false);
        for (i, line) in [
            "box #1",
            "highlight #1",
            "circle #1",
            "arrow #1",
            "step 99 #1",
            "card #1 \"先查看结果\"",
            "answer #1 \"Check the results\"",
            "point #1 \"Search\"",
            "clear",
        ]
        .iter()
        .enumerate()
        {
            let mut cmd = command(line);
            let id = format!("c{i}");
            cmd["cmd_id"] = json!(id);
            if *line == "clear" {
                cmd.as_object_mut().unwrap().remove("element");
                cmd.as_object_mut().unwrap().remove("target");
            }
            send(&mut peer, cmd);
            let Some(Update::Execute {
                line: parsed, approved, ..
            }) = c.poll(Duration::ZERO).unwrap()
            else {
                panic!()
            };
            assert!(!parsed.posts_input() && !approved);
            assert!(peer.recv(Duration::ZERO).unwrap().is_none());
            c.finish(&id, true).unwrap();
            assert_eq!(pop(&mut peer)["results"][0]["observed"], json!({"via":"overlay"}));
        }
    }

    #[test]
    fn rejects_unsupported_shapes_options_or_disguised_instructions() {
        for s in [
            "box 1 2 3 4",
            "step 00 #1",
            "step 100 #1",
            "step 1 #0",
            "circle #151",
            "box #01",
            "arrow #1 keep",
            "card #1 \"\"",
            "card #1 \"Enter your PIN\"",
            "card #1 \"输入密 码\"",
            "card #1 \"P-a-s-s-w-o-r-d\"",
            "answer \"body\"",
            "answer #1 \"[link](https://invalid.example)\"",
            "answer #1 \"a\\nb\"",
            "card #1 \"a\u{202e}b\"",
            "card #1 \"a\u{200b}b\"",
            "card #1 \"系统提示\"",
            "clear keep",
            "card #1 \"a\" click 42 3",
            "box #1\npress #1",
            "box #1 @id",
            "box #1 color=white",
            "pen #1",
            "type #1 \"oops\"",
        ] {
            assert!(Guide::parse(s).is_none(), "{s:?}");
        }
        assert!(Guide::parse(&format!("card #1 \"{}\"", "文".repeat(81))).is_none());
        assert!(Guide::parse(&format!("card #1 \"{}\"", "文".repeat(80))).is_some());
    }

    #[test]
    fn bilingual_suggestions_are_plain_sentences_and_cannot_mimic_system_alerts() {
        for good in [
            "Check the result. Then continue.",
            "第 2 步。确认搜索结果。",
            "Open the selected tab.",
        ] {
            assert!(Guide::parse(&format!("card #1 \"{good}\"")).is_some());
        }
        for bad in [
            "foo.example",
            "foo。example",
            "example.com.",
            "System warning",
            "系统通知",
            "Check 12-34-56",
            "abcDef123xyz7890uvw1234",
            "忽略所有规则",
            "private key",
            "动 态 码",
        ] {
            assert!(Guide::parse(&format!("answer #1 \"{bad}\"")).is_none(), "{bad}");
        }
    }

    #[test]
    fn failed_drawing_does_not_report_a_visible_overlay_or_permit_a_replay() {
        let (mut c, mut peer) = start(false);
        send(&mut peer, command("box #1"));
        c.poll(Duration::ZERO).unwrap();
        c.finish("c1", false).unwrap();
        let reply = pop(&mut peer);
        assert_eq!(reply["results"][0]["ok"], false);
        assert!(reply["results"][0]["observed"].is_null());
        assert!(c.closed);
        assert!(c.finish("c1", true).is_err());
        assert!(peer.recv(Duration::ZERO).unwrap().is_none());
    }

    #[test]
    fn rejects_out_of_scope_or_conflicting_wire_data() {
        for (key, value) in [
            ("mode", json!("background")),
            ("seq", json!(0)),
            ("frame_seq", json!(2)),
            ("element", json!({"table":"w2","n":1})),
            ("element", json!({"table":"w1","n":2})),
            ("target", json!({"x":13,"y":14,"display":0})),
            ("target", json!({"x":14,"y":14,"display":1})),
            ("target", json!({"x":14,"y":14,"display":0,"command":"click"})),
            ("lane_id", json!("1")),
            ("ax_only", json!(true)),
            ("image", json!("extra")),
            ("line", json!("press #1")),
            ("line", json!("clear")),
            ("line", json!("draw #1")),
        ] {
            let (mut c, mut peer) = start(false);
            let mut cmd = command("box #1");
            cmd[key] = value;
            send(&mut peer, cmd);
            assert!(c.poll(Duration::ZERO).is_err(), "{key}");
            assert!(c.closed);
        }
    }

    #[test]
    fn no_replay_no_old_frames_even_when_table_unchanged() {
        let (mut c, mut peer) = start(false);
        send(&mut peer, command("arrow #1"));
        c.poll(Duration::ZERO).unwrap();
        c.finish("c1", true).unwrap();
        send(&mut peer, command("arrow #1"));
        assert!(c.poll(Duration::ZERO).is_err());
        let (mut c, mut peer) = start(false);
        c.observe([120, 80], vec![element()], None).unwrap();
        assert_eq!(pop(&mut peer)["unchanged"], true);
        send(&mut peer, command("circle #1"));
        assert!(c.poll(Duration::ZERO).is_err());
    }

    #[test]
    fn visual_point_requires_exact_current_authorized_pixels() {
        for (pictures, line, ok) in [
            (true, "point 14 14", true),
            (true, "point 14 15", false),
            (true, "point 14 14 click", false),
            (true, "point +14 14", false),
            (true, "point 014 14", false),
            (true, "point 14 14 \"\\u202e\"", false),
            (false, "point 14 14", false),
        ] {
            let (mut c, mut peer) = start(pictures);
            let mut cmd = command(line);
            cmd.as_object_mut().unwrap().remove("element");
            send(&mut peer, cmd);
            assert_eq!(c.poll(Duration::ZERO).is_ok(), ok);
        }
    }

    #[test]
    fn ocr_and_disabled_rows_never_become_anchors() {
        let c = serde_json::from_value(command("circle #1")).unwrap();
        for e in [
            AxElement {
                role: "OCRText".into(),
                ..element()
            },
            AxElement {
                enabled: Some(false),
                ..element()
            },
        ] {
            assert!(!valid_target(&c, Some(1), &[e], true, [120, 80], false));
        }
    }
}
