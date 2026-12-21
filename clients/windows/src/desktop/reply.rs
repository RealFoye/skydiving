//! A spoken clarification can supply text to one pending question. It must
//! never approve an action or become a replacement task.
use super::{guide_request, policy, route};
use freefall_client_core::session::window::Question;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Handling {
    Invalid,
    Private,
    Check,
    Answer,
}

fn mentions_secret(text: &str) -> bool {
    let lower = text.to_ascii_lowercase().replace(['-', '_'], " ");
    [
        "密码",
        "密碼",
        "口令",
        "验证码",
        "驗證碼",
        "动态码",
        "動態碼",
        "校验码",
        "安全码",
        "安全碼",
        "密钥",
        "密鑰",
        "私钥",
        "私鑰",
        "令牌",
        "助记词",
        "助記詞",
        "password",
        "passcode",
        "passphrase",
        "verification code",
        "security code",
        "one time code",
        "auth code",
        "access token",
        "api key",
        "apikey",
        "private key",
        "secret key",
        "bearer ",
        "seed phrase",
    ]
    .iter()
    .any(|word| lower.contains(word))
        || lower
            .split(|c: char| !c.is_ascii_alphanumeric())
            .any(|w| matches!(w, "pin" | "otp" | "2fa" | "totp"))
}

fn code_digits(text: &str) -> usize {
    let mut digits = 0;
    for c in text.trim_end_matches(['。', '.', '！', '!']).chars() {
        if c.is_numeric() || "零〇一二三四五六七八九幺".contains(c) {
            digits += 1;
        } else if !matches!(c, ' ' | '-' | '，' | ',') {
            return 0;
        }
    }
    digits
}

fn token_like(text: &str) -> bool {
    text.split(|c: char| !c.is_ascii_alphanumeric() && !"-_+/=.".contains(c))
        .any(|word| {
            let lower = word.to_ascii_lowercase();
            (word.len() >= 10
                && ["sk-", "ghp_", "github_pat_", "xoxb-", "akia"]
                    .iter()
                    .any(|p| lower.starts_with(p)))
                || (word.len() >= 24
                    && word.contains(|c: char| c.is_ascii_alphabetic())
                    && word.contains(|c: char| c.is_ascii_digit()))
        })
}

fn review_only(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    policy::is_high_risk_label(text)
        || mentions_secret(text)
        || [
            "授权",
            "授權",
            "批准",
            "确认",
            "確認",
            "同意",
            "允许",
            "允許",
            "是否",
            "继续吗",
            "繼續嗎",
            "可以吗",
            "要不要",
            "发给",
            "發給",
            "银行卡",
            "银行卡号",
            "身份证",
            "手机号",
            "邮箱",
            "地址",
            "authorize",
            "authorise",
            "permission",
            "go ahead",
            "should i ",
            "may i ",
            "do you want me to ",
            "phone number",
            "email",
            "address",
            "credit card",
            "bank account",
        ]
        .iter()
        .any(|s| lower.contains(s))
        || lower.split(|c: char| !c.is_ascii_alphabetic()).any(|w| {
            matches!(
                w,
                "approve" | "approved" | "confirm" | "allow" | "proceed" | "consent" | "agree"
            )
        })
}

/// Both the user-authored goal and the model's question are untrusted as
/// authorization. A clear, short answer still needs a complete visible preview.
pub fn handling(goal: &str, prompt: &str, answer: &str) -> Handling {
    let Some(answer) = Question::reply_text(answer) else {
        return Handling::Invalid;
    };
    let digits = code_digits(answer);
    if mentions_secret(answer)
        || token_like(answer)
        || (6..=8).contains(&digits)
        || (digits > 0 && mentions_secret(prompt))
    {
        return Handling::Private;
    }
    let lower = answer
        .trim_end_matches(['。', '.', '!', '！'])
        .trim()
        .to_ascii_lowercase();
    if [goal, prompt, answer].into_iter().any(review_only)
        || digits >= 4
        || answer.chars().count() > 64
        || !answer.chars().any(char::is_alphanumeric)
        || answer.contains(['?', '？', '@', '…'])
        || answer.contains("...")
        || guide_request::requested(answer)
        || route::requested_open(&lower)
        || route::parse(&lower).is_some()
        || crate::agent::local_steps(&lower).is_some()
        || [
            "可以",
            "好的",
            "继续",
            "繼續",
            "执行",
            "執行",
            "不确定",
            "大概",
            "好像",
            "取消",
            "停止",
        ]
        .iter()
        .any(|s| lower.starts_with(s))
        || matches!(
            lower.as_str(),
            "是" | "对" | "對" | "好" | "嗯" | "啊" | "行" | "没问题" | "没错"
        )
        || lower.split(|c: char| !c.is_ascii_alphabetic()).any(|w| {
            matches!(
                w,
                "yes" | "yeah" | "ok" | "okay" | "sure" | "continue" | "cancel" | "stop" | "maybe" | "um"
            )
        })
    {
        Handling::Check
    } else {
        Handling::Answer
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_clear_answers_are_eligible_for_a_short_voice_preview() {
        for answer in ["蓝色", "深红色", "the left one", "two", "三点半", "12"] {
            assert_eq!(handling("画个圈", "用什么颜色？", answer), Handling::Answer, "{answer}");
        }
        for answer in [
            " yes! ",
            "OK",
            "同意",
            "可以",
            "继续执行",
            "删除",
            "发送",
            "maybe",
            "蓝色？",
            "打开记事本",
            "click Save",
            "2026",
            &"甲".repeat(65),
        ] {
            assert_eq!(handling("画图", "选哪项？", answer), Handling::Check, "{answer}");
        }
        for (goal, prompt) in [
            ("向大家发送通知", "哪个颜色？"),
            ("画图", "我可以提交吗？"),
            ("edit", "Should I delete the original?"),
            ("edit", "May I proceed?"),
            ("edit", "Enter your password"),
        ] {
            assert_eq!(handling(goal, prompt, "blue"), Handling::Check);
        }
    }

    #[test]
    fn invalid_and_credential_like_answers_never_auto_submit() {
        for answer in [
            "验证码 345678",
            "一二三四五六",
            "123 456",
            "１２３４５６",
            "sk-synthetic-test",
            "ABC012345678901234567890",
        ] {
            assert_eq!(handling("test", "detail", answer), Handling::Private);
        }
        assert_eq!(handling("test", "What is your PIN?", "1234"), Handling::Private);
        for answer in ["", "a\u{a0}b", "a\u{2060}b", &"字".repeat(1001)] {
            assert_eq!(handling("test", "detail", answer), Handling::Invalid);
        }
    }
}
