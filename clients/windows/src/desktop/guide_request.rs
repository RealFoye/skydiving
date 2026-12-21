//! A narrow, one-way override for a user-authored single-window request.
//! Detection never rewrites the goal, grants a capability or selects a window.

// Keep a placeholder for a quoted object (e.g. “导出”按钮在哪儿). Removing it
// altogether would join unrelated words or expose a new command prefix.
fn visible(line: &str) -> String {
    let mut text = String::new();
    let mut end = None;
    let mut escaped = false;
    for (i, c) in line.char_indices() {
        let apostrophe = matches!(c, '\'' | '’')
            && line[..i].ends_with(|c: char| c.is_ascii_alphabetic())
            && (end.is_none() || line[i + c.len_utf8()..].starts_with(|c: char| c.is_ascii_alphabetic()));
        if let Some(close) = end {
            if escaped {
                escaped = false;
            } else if c == '\\' && matches!(close, '"' | '\'') {
                escaped = true;
            } else if c == close && !apostrophe {
                end = None;
            }
            continue;
        }
        end = match c {
            '`' => Some('`'),
            '「' => Some('」'),
            '『' => Some('』'),
            '“' => Some('”'),
            '‘' => Some('’'),
            '"' | '\'' if !apostrophe => Some(c),
            _ => None,
        };
        if end.is_some() {
            text.push('□');
        } else if matches!(c, '\n' | '\r') {
            // Keep clause boundaries outside quoted searches and document text.
            text.push('\n');
        } else if c.is_whitespace() {
            if !text.ends_with(' ') {
                text.push(' ');
            }
        } else {
            text.push(match c {
                '’' => '\'',
                '請' => '请',
                '問' => '问',
                '訴' => '诉',
                '麼' => '么',
                '樣' => '样',
                '這' => '这',
                '個' => '个',
                '鈕' => '钮',
                '裡' => '里',
                '兒' => '儿',
                '幫' => '帮',
                '給' => '给',
                '該' => '该',
                '動' => '动',
                '執' => '执',
                '別' => '别',
                '僅' => '仅',
                '實' => '实',
                '際' => '际',
                '導' => '导',
                '驟' => '骤',
                _ => c.to_ascii_lowercase(),
            });
        }
    }
    text
}

fn omit<'a>(s: &'a str, prefixes: &[&str]) -> &'a str {
    prefixes
        .iter()
        .find_map(|p| s.strip_prefix(p))
        .unwrap_or(s)
        .trim_start()
}

fn opening(text: &str) -> &str {
    let s = omit(
        text.trim_start(),
        &["请问", "请你", "你能不能", "请", "麻烦你", "麻烦", "please ", "please,"],
    );
    let s = s.trim_start_matches(['，', ',', ':', '：', ' ']);
    let s = omit(s, &["帮我", "could you ", "would you ", "can you "]);
    omit(s, &["please ", "just ", "only ", "只", "仅", "先"])
}

const BREAKS: [char; 11] = ['\n', '，', ',', '。', '.', '；', ';', '!', '！', '?', '？'];

fn teaching(s: &str) -> bool {
    let first = s.split(BREAKS).next().unwrap_or("").trim();
    if matches!(
        first,
        "指引" | "指导" | "给步骤" | "给我步骤" | "提供步骤" | "告诉我步骤" | "告诉我位置"
    ) || [
        "教我",
        "指导我",
        "指引我",
        "给我指引",
        "指给我看",
        "how do i ",
        "how can i ",
        "how should i ",
        "how to ",
        "where is ",
        "where's ",
        "where are ",
        "where do i ",
        "where can i ",
        "show me how ",
        "show me where ",
        "tell me how ",
        "tell me where ",
        "tell me what to ",
        "teach me how ",
        "teach me to ",
        "explain how ",
        "explain where ",
        "walk me through ",
        "guide me through ",
    ]
    .iter()
    .any(|p| s.starts_with(p))
    {
        return true;
    }
    let s = omit(
        s,
        &["告诉我", "解释一下", "解释", "我只想知道", "我想知道", "我应该", "我该"],
    );
    if ["怎么", "怎样"].iter().any(|prefix| {
        s.strip_prefix(prefix)
            .is_some_and(|rest| matches!(rest.split(BREAKS).next(), Some("都行" | "都可以" | "都好")))
    }) {
        return false;
    }
    if ["怎么", "怎样", "如何", "在哪里", "在哪儿"]
        .iter()
        .any(|p| s.starts_with(p))
    {
        return true;
    }
    // A bare location question needs a narrow subject. In particular, don't
    // turn a search or dictation ending in “这个按钮在哪里” into guidance.
    let s = s.trim_end_matches(['?', '？', '。', '！', '!', '.', ' ']);
    let Some(subject) = ["在哪里", "在哪儿", "在哪"].iter().find_map(|p| s.strip_suffix(p)) else {
        return false;
    };
    let subject = subject.trim_end();
    subject.starts_with("指出")
        || matches!(
            omit(subject, &["这个", "那个", "□", "搜索", "保存", "导出"]),
            "按钮" | "菜单" | "选项" | "工具" | "图标" | "开关" | "输入框"
        )
}

fn hands_off(clause: &str) -> bool {
    // Dictation may insert spaces within Chinese words. Keep English word
    // boundaries and only match whole clauses, never a scoped restriction.
    let compact;
    let clause = if !clause.is_ascii() && clause.contains(' ') {
        compact = clause.replace(' ', "");
        compact.as_str()
    } else {
        clause.trim()
    };
    matches!(
        opening(clause),
        "不要操作"
            | "别操作"
            | "不要执行"
            | "别执行"
            | "别动手"
            | "不要动手"
            | "不要替我操作"
            | "不要代我操作"
            | "不要帮我操作"
            | "别替我操作"
            | "勿操作"
            | "勿执行"
            | "不要做任何操作"
            | "不要实际操作"
            | "别实际操作"
            | "不要进行任何操作"
            | "不要任何操作"
            | "instructions only"
            | "guidance only"
            | "explanation only"
            | "do not perform any actions"
            | "don't perform any actions"
            | "do not act"
            | "don't act"
            | "do not operate"
            | "don't operate"
            | "do not take action"
            | "don't take action"
            | "do not do it for me"
            | "don't do it for me"
            | "do not click anything"
            | "don't click anything"
    )
}

pub fn requested(line: &str) -> bool {
    let text = visible(line);
    teaching(opening(&text)) || text.split(BREAKS).any(hands_off)
}

/// Only a positive teaching question may follow an independently authorized
/// app launch. A blanket no-action clause takes priority over both steps.
pub fn teaching_after_open(line: &str) -> bool {
    let text = visible(line);
    teaching(opening(&text)) && !text.split(BREAKS).any(hands_off) && !local_only(line)
}

/// An explicit local route can contain private titles or text from another
/// window. In guide mode it must neither run nor become a new shared goal.
pub fn local_only(line: &str) -> bool {
    let lower = line.trim().to_ascii_lowercase();
    let text = visible(&lower);
    let direct_route = |clause: &str| {
        let s = opening(clause);
        ["打开", "開啟", "切换到", "切換到", "open ", "switch to "]
            .iter()
            .any(|p| s.starts_with(p))
    };
    super::content::has_slot(&lower)
        || super::ocr::requested(true, &lower)
        || matches!(lower.as_str(), "读取窗口" | "读取内容" | "read window")
        || super::route::requested_open(&lower)
        || super::route::parse(&lower).is_some()
        || direct_route(&text)
        || (text.split(BREAKS).any(hands_off) && text.split(BREAKS).any(direct_route))
        || (text.contains("读取包含") && (text.contains("从□") || text.contains("填到")))
        || (text.contains("read containing ") && (text.contains("from □") || text.contains("fill into ")))
}

// A polite or differently capitalized variant can resemble an app route
// without qualifying for one. Use the normalized form ONLY to stop locally.
pub fn unbound_follow_up(line: &str) -> bool {
    let lower = line.to_ascii_lowercase();
    super::route::parse(opening(&lower)).is_some_and(|r| requested(&r.task))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shared_examples_cover_both_directions() {
        let mut counts = [0, 0];
        for row in include_str!("../../../../protocol/guide-requests.tsv").lines() {
            let (label, line) = row.split_once('\t').unwrap();
            let guide = match label {
                "guide" => true,
                "pass" => false,
                _ => panic!("unexpected guide fixture label {label}"),
            };
            assert_eq!(requested(line), guide, "{line}");
            counts[usize::from(guide)] += 1;
        }
        assert_eq!(counts, [43, 64]);
    }

    #[test]
    fn preserve_standalone_limits_across_line_breaks_and_spacing() {
        for line in [
            "打开浏览器\n不要操作",
            "Open Word.\r\nDon't click anything.",
            "打开设置。请 先 不 要 实 际 操 作。",
            "画树，别点其他画布。\n不要操作。",
            "画一棵树。請勿執行。",
        ] {
            assert!(requested(line), "{line}");
            assert!(!teaching_after_open(line), "{line}");
        }
        for line in [
            "在 Word 输入「标题\n不要操作」",
            "搜索 `如何打开设置，不要操作。`",
            "打开记事本\n不要操作其他窗口",
            "画树，别点其他画布。",
        ] {
            assert!(!requested(line), "{line}");
        }
    }

    #[test]
    fn quoted_objects_and_contractions_do_not_change_the_instruction() {
        for line in [
            "输入『怎样画树。不要操作』",
            "Type 'Check this, don't do it for me.'",
            r#"Type "Quote: \"Save\", do not act.""#,
            "Search for ‘Don't act, how do I export?’",
            "Search for where is the menu",
            "打开“文件”，不要操作其他窗口。",
            "Do not act on another window, type hello",
            "Tell me what time it is and type it",
            "Show me the how to guide",
        ] {
            assert!(!requested(line), "{line}");
        }
        for line in [
            "“保存”按钮在哪？",
            "告诉我怎样打开文件",
            "Open ‘File’, don’t do it for me!",
            "Update the users' settings, do not act.",
            "Please, show me how to print.",
            "在这里画树；不要操作。",
        ] {
            assert!(requested(line), "{line}");
        }
    }
}
