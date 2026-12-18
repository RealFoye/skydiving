//! Authenticated by the parent-owned transport and bound again to the
//! native window before execution. The service never gets to choose a lane.
use crate::protocol::{Envelope, ev};
use serde_json::{Value, json};

#[derive(Clone)]
pub struct LaneTag {
    id: u8,
    app: String,
    group: String,
    window: String,
}

impl LaneTag {
    pub fn new(id: u8, app: &str, group: &str, window: &str) -> Result<Self, String> {
        let valid_group = group.len() == 36
            && group.bytes().enumerate().all(|(i, c)| match i {
                8 | 13 | 18 | 23 => c == b'-',
                14 => c == b'4',
                19 => matches!(c, b'8' | b'9' | b'a' | b'b'),
                _ => c.is_ascii_digit() || (b'a'..=b'f').contains(&c),
            });
        if !(1..=3).contains(&id) || app.trim().is_empty() || app.chars().count() > 80 || app.chars().any(|c| {
            c.is_control()
                || (c != ' ' && c.is_whitespace())
                || matches!(c, '\u{200B}'..='\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2060}'..='\u{206F}' | '\u{FEFF}')
        }) || !valid_group || !(1..=128).contains(&window.len())
            || !window
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b".:_-".contains(&b))
        {
            return Err("invalid lane identity".into());
        }
        Ok(Self {
            id,
            app: app.into(),
            group: group.into(),
            window: window.into(),
        })
    }

    pub(super) fn app(&self) -> &str {
        &self.app
    }

    pub(super) fn table(&self, seq: u32) -> String {
        format!("l{}w{seq}", self.id)
    }

    fn slot(&self) -> &'static str {
        ["1", "2", "3"][usize::from(self.id - 1)]
    }

    fn color(&self) -> &'static str {
        ["#245AD3", "#047568", "#8544B8"][usize::from(self.id - 1)]
    }

    pub(super) fn attach(&self, data: &mut Value) {
        data["lane_id"] = json!(self.slot());
        data["lane_label"] = json!(self.app);
        data["lane_color"] = json!(self.color());
        data["lane_group"] = json!(self.group);
        data["lane_window"] = json!(self.window);
    }

    pub(super) fn accepts(&self, env: &Envelope) -> bool {
        let d = &env.data;
        let required = matches!(
            env.kind.as_str(),
            ev::SESSION_CREATED | ev::COMMANDS | ev::CONFIRM_REQUEST | ev::TASK_UPDATED | ev::INK_DRAW
        );
        if !required {
            return !env.lane_tagged();
        }
        if d["lane_id"] != self.slot()
            || d["lane_label"] != self.app
            || d["lane_color"] != self.color()
            || d.as_object().is_none_or(|map| {
                map.keys()
                    .any(|k| k.starts_with("lane_") && !matches!(k.as_str(), "lane_id" | "lane_label" | "lane_color"))
            })
        {
            return false;
        }
        if env.kind == ev::COMMANDS {
            let Some([item]) = d["cmds"].as_array().map(Vec::as_slice) else {
                return false;
            };
            if item.as_object().is_none_or(|obj| {
                obj.keys().any(|k| {
                    !matches!(
                        k.as_str(),
                        "line" | "mode" | "cmd_id" | "seq" | "frame_seq" | "element" | "ax_only"
                    )
                })
            }) {
                return false;
            }
            if let Some(el) = item.get("element") {
                if item.get("ax_only") != Some(&Value::Bool(true))
                    || el
                        .as_object()
                        .is_none_or(|obj| obj.len() != 2 || !obj.contains_key("table") || !obj.contains_key("n"))
                {
                    return false;
                }
            } else if item.get("ax_only").is_some() {
                return false;
            }
        }
        true
    }
}
