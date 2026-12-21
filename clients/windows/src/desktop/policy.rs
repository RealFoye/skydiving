//! Unified permission and confirmation policy aligned with macOS `automaticActionsAcknowledgedV1`.
//! Default is always ask. Opt-in requires idle state plus explicit risk acknowledgement,
//! can be revoked at any time (stopping active work), and never bypasses high-risk UIA
//! buttons, cross-window transfers, or visual pointer gestures.
use super::{Action, gesture::Gesture, readiness::After};
use crate::agent::Mode;
use std::sync::mpsc;
use std::time::Duration;

const HIGH_RISK_ZH: &[&str] = &[
    "发送",
    "發送",
    "群发",
    "群發",
    "发出",
    "發出",
    "删除",
    "刪除",
    "清空",
    "移除",
    "销毁",
    "銷毀",
    "付款",
    "支付",
    "转账",
    "转帐",
    "轉帳",
    "轉賬",
    "下单",
    "下單",
    "购买",
    "購買",
    "充值",
    "提交",
    "发布",
    "發布",
    "發佈",
    "推送",
    "注销",
    "註銷",
    "卸载",
    "卸載",
    "格式化",
    "退出登录",
    "退出登錄",
    "登出",
];

const HIGH_RISK_EN: &[&str] = &[
    "send",
    "resend",
    "delete",
    "remove",
    "erase",
    "purge",
    "clear",
    "pay",
    "payment",
    "purchase",
    "buy",
    "checkout",
    "transfer",
    "submit",
    "publish",
    "push",
    "uninstall",
    "format",
    "logout",
    "signout",
];

/// Split ASCII labels into lowercase words across punctuation, digits, and
/// camelCase/PascalCase boundaries (e.g. `SendButton` -> `["send", "button"]`,
/// `XMLDeleteBtn` -> `["xml", "delete", "btn"]`, `Display` -> `["display"]`).
fn split_en_words(label: &str) -> Vec<String> {
    let mut words = Vec::new();
    let chars: Vec<char> = label.chars().collect();
    let mut cur = String::new();
    for (i, &c) in chars.iter().enumerate() {
        if !c.is_ascii_alphabetic() {
            if !cur.is_empty() {
                words.push(std::mem::take(&mut cur));
            }
            continue;
        }
        let prev = i.checked_sub(1).and_then(|j| chars.get(j).copied());
        let next = chars.get(i + 1).copied();
        let camel_boundary = !cur.is_empty()
            && c.is_ascii_uppercase()
            && (prev.is_some_and(|p| p.is_ascii_lowercase())
                || (prev.is_some_and(|p| p.is_ascii_uppercase()) && next.is_some_and(|n| n.is_ascii_lowercase())));
        if camel_boundary {
            words.push(std::mem::take(&mut cur));
        }
        cur.push(c.to_ascii_lowercase());
    }
    if !cur.is_empty() {
        words.push(cur);
    }
    words
}

/// Match destructive, financial, or external-delivery action labels using
/// native OS UIA button text (never trust an untrusted model label alone).
pub fn is_high_risk_label(label: &str) -> bool {
    let trimmed = label.trim();
    if trimmed.is_empty() {
        return false;
    }
    if HIGH_RISK_ZH.iter().any(|kw| trimmed.contains(kw)) {
        return true;
    }
    let words = split_en_words(trimmed);
    if words.iter().any(|word| HIGH_RISK_EN.contains(&word.as_str())) {
        return true;
    }
    words
        .windows(2)
        .any(|pair| matches!((pair[0].as_str(), pair[1].as_str()), ("sign" | "log", "out")))
}

/// Deliver a preview modal decision to the worker thread without ever racing a
/// `true` approval onto a rejected or expired prompt.
pub fn resolve_preview(approved: bool, elapsed: Duration, reply: &mpsc::Sender<bool>) -> bool {
    if !approved || elapsed > Duration::from_secs(60) {
        let _ = reply.send(false);
        return false;
    }
    reply.send(true).is_ok()
}

/// Explicit opt-in state mirroring macOS `AppState.setAutomaticActions`.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub struct AutoConfirm {
    enabled: bool,
}

impl AutoConfirm {
    pub fn from_saved(acknowledged_v1: bool) -> Self {
        Self {
            enabled: acknowledged_v1,
        }
    }

    pub fn enabled(self) -> bool {
        self.enabled
    }

    /// Enabling requires both an idle client and explicit risk acknowledgement.
    pub fn enable(&mut self, busy: bool, acknowledged: bool) -> bool {
        if busy || !acknowledged {
            return false;
        }
        self.enabled = true;
        true
    }

    /// Revoking is always allowed; returns `true` if active work must be stopped.
    pub fn revoke(&mut self, busy: bool) -> bool {
        let was_enabled = self.enabled;
        self.enabled = false;
        was_enabled && busy
    }
}

/// Decide whether one concrete action requires explicit user confirmation.
pub fn needs_confirmation(
    mode: Mode,
    auto_actions_v1: bool,
    action: &Action,
    after: Option<&After>,
    cross_window: bool,
) -> bool {
    // Hard invariants: never skipped even with opt-in auto-confirm.
    if cross_window {
        return true;
    }
    if matches!(
        action,
        Action::Gesture(Gesture::Point(_) | Gesture::Drag(_, _) | Gesture::Stroke(_))
    ) {
        return true;
    }
    if let Action::Click(name) = action
        && is_high_risk_label(name)
    {
        return true;
    }
    if !auto_actions_v1 {
        return mode.review_step(action, after);
    }
    // With explicit v1 opt-in, routine in-window UIA steps, window resize,
    // scroll and safe navigation keys skip repetitive confirmation.
    matches!(mode, Mode::Guide)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::desktop::{Control, Kind};

    fn btn(name: &str) -> Control {
        Control {
            kind: Kind::Button,
            name: name.into(),
            id: name.into(),
            bounds: [0, 0, 20, 20],
        }
    }

    #[test]
    fn high_risk_label_catches_external_and_destructive_buttons_without_false_positives() {
        for risky in [
            "发送",
            "發送",
            "确认发送",
            "立即付款",
            "删除草稿",
            "刪除檔案",
            "轉帳確認",
            "提交订单",
            "退出登錄",
            "Send",
            "Send Now",
            "SendButton",
            "DeleteAccount",
            "XMLSubmitBtn",
            "SignOut",
            "Log Out",
            "Delete all",
            "Pay $50",
            "Submit form",
            "Publish",
        ] {
            assert!(is_high_risk_label(risky), "expected high risk: {risky}");
        }
        for safe in [
            "搜索",
            "查看结果",
            "下一步",
            "设置",
            "Search",
            "Display",
            "Replay",
            "DisplaySettings",
            "ReplayButton",
            "Next",
        ] {
            assert!(!is_high_risk_label(safe), "unexpected high risk: {safe}");
        }
    }

    #[test]
    fn preview_rejection_or_timeout_never_sends_approval() {
        // Explicit user denial must deliver `false`, never `true`.
        let (tx, rx) = mpsc::channel();
        assert!(!resolve_preview(false, Duration::from_secs(1), &tx));
        assert_eq!(rx.try_recv(), Ok(false));

        // Expired confirmation must also deliver `false`, even if `approved` is true.
        let (tx, rx) = mpsc::channel();
        assert!(!resolve_preview(true, Duration::from_secs(61), &tx));
        assert_eq!(rx.try_recv(), Ok(false));

        // Timely explicit approval delivers `true`.
        let (tx, rx) = mpsc::channel();
        assert!(resolve_preview(true, Duration::from_secs(5), &tx));
        assert_eq!(rx.try_recv(), Ok(true));

        // Disconnected worker returns false cleanly without panicking.
        let (tx, rx) = mpsc::channel();
        drop(rx);
        assert!(!resolve_preview(true, Duration::from_secs(1), &tx));
    }

    #[test]
    fn opt_in_requires_idle_and_acknowledgement_and_revoke_stops_busy_work() {
        let mut gate = AutoConfirm::default();
        assert!(!gate.enabled());
        assert!(!gate.enable(false, false));
        assert!(!gate.enable(true, true));
        assert!(!gate.enabled());
        assert!(gate.enable(false, true));
        assert!(gate.enabled());
        assert!(gate.revoke(true));
        assert!(!gate.enabled());
        assert!(!gate.revoke(true));
    }

    #[test]
    fn auto_confirm_never_skips_high_risk_transfers_or_pointer_gestures() {
        let fill = Action::Fill {
            field: "关键词".into(),
            value: "春游".into(),
        };
        let search = Action::Click("搜索".into());
        let send = Action::Click("发送".into());
        let del = Action::Click("Delete file".into());
        let point = Action::Gesture(Gesture::Point([500, 300]));
        let drag = Action::Gesture(Gesture::Drag([100, 100], [500, 500]));
        let scroll = Action::Gesture(Gesture::Scroll([500, 500], -3));
        let key = Action::Gesture(Gesture::Key("pagedown"));
        let after_click = After::Invoked(vec![btn("搜索")]);

        // Default (opt-in OFF): preserves strict v17/v20 rules.
        assert!(needs_confirmation(Mode::Review, false, &fill, None, false));
        assert!(!needs_confirmation(Mode::AutoFill, false, &fill, None, false));
        assert!(needs_confirmation(
            Mode::AutoFill,
            false,
            &fill,
            Some(&after_click),
            false
        ));
        assert!(needs_confirmation(Mode::AutoFill, false, &search, None, false));

        // Explicit opt-in ON: routine in-window actions run smoothly...
        assert!(!needs_confirmation(Mode::Review, true, &fill, None, false));
        assert!(!needs_confirmation(Mode::Review, true, &search, None, false));
        assert!(!needs_confirmation(
            Mode::Review,
            true,
            &fill,
            Some(&after_click),
            false
        ));
        assert!(!needs_confirmation(Mode::Review, true, &scroll, None, false));
        assert!(!needs_confirmation(Mode::Review, true, &key, None, false));

        // ...while high-risk buttons, cross-window transfers and visual point/drag ALWAYS confirm!
        assert!(needs_confirmation(Mode::Review, true, &send, None, false));
        assert!(needs_confirmation(Mode::Review, true, &del, None, false));
        assert!(needs_confirmation(Mode::Review, true, &fill, None, true));
        assert!(needs_confirmation(Mode::Review, true, &point, None, false));
        assert!(needs_confirmation(Mode::Review, true, &drag, None, false));
    }
}
