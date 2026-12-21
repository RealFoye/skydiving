//! Resolve an explicit user destination locally, never a model or page-provided command.
use super::{
    Action, Issue, Target, clean,
    content::{self, Row, Selection},
};
use std::time::Instant;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Transfer {
    pub source: String,
    pub contains: String,
    pub field: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Route {
    /// Only an explicit user-authored open request may start another process.
    pub open: bool,
    pub destination: String,
    pub task: String,
    pub transfer: Option<Transfer>,
}

fn quoted(s: &str) -> Option<(&str, &str)> {
    for (l, r) in [('「', '」'), ('“', '”'), ('"', '"')] {
        if let Some(rest) = s.strip_prefix(l) {
            let (v, tail) = rest.split_once(r)?;
            return (!v.trim().is_empty() && !v.contains(l)).then_some((v, tail.trim()));
        }
    }
    None
}

/// Keep malformed local launch attempts out of the model fallback.
pub fn requested_open(line: &str) -> bool {
    let s = line.trim_start();
    let s = s.strip_prefix("请").unwrap_or(s).trim_start();
    s.starts_with("打开") || s.starts_with("open ") || s.starts_with("Open ")
}

/// Only the user's direct app request belongs in the window task runner.
/// Never extract an embedded command from prose or turn a question into a launch.
pub fn spoken_window_request(line: &str) -> bool {
    if super::guide_request::requested(line) || line.trim_end().ends_with(['?', '？']) {
        return false;
    }
    let Some(request) = parse(line) else {
        return false;
    };
    // parse already normalized 请 and matched an open/switch prefix.
    request.transfer.is_none()
}

pub fn parse(line: &str) -> Option<Route> {
    if !clean(line) || line.chars().count() > 1800 {
        return None;
    }
    let s = line.trim().trim_end_matches(['。', '！']);
    let s = s.strip_prefix("请").unwrap_or(s).trim();
    if let Some(t) = s.strip_prefix('从').or_else(|| s.strip_prefix("from ")) {
        let (source, rest) = quoted(t.trim())?;
        let (contains, rest) = quoted(
            rest.strip_prefix("读取包含")
                .or_else(|| rest.strip_prefix("read containing "))?
                .trim(),
        )?;
        let dest = rest
            .strip_prefix("的文字，填到")
            .or_else(|| rest.strip_prefix("的文字填到"))
            .or_else(|| rest.strip_prefix("fill into "))?
            .trim();
        let (dest, end) = quoted(dest)?;
        let (field, end) = if end.is_empty() {
            ("", "")
        } else {
            let after = end
                .strip_prefix("的")
                .or_else(|| end.strip_prefix("里的"))
                .or_else(|| end.strip_prefix("field "))?;
            quoted(after.trim())?
        };
        if !end.is_empty() || contains.chars().count() > 128 || field.chars().count() > 150 || content::has_slot(field)
        {
            return None;
        }
        return Some(Route {
            open: false,
            destination: dest.into(),
            task: String::new(),
            transfer: Some(Transfer {
                source: source.into(),
                contains: contains.into(),
                field: field.into(),
            }),
        });
    }
    let t = s
        .strip_prefix("打开")
        .or_else(|| s.strip_prefix("切换到"))
        .or_else(|| s.strip_prefix("open "))
        .or_else(|| s.strip_prefix("Open "))
        .or_else(|| s.strip_prefix("Switch to "))
        .or_else(|| s.strip_prefix("switch to "))?
        .trim();
    // Speech recognition often punctuates a standalone app name. Do not
    // trim arbitrary filenames, arguments or the user's follow-up text.
    let t = t
        .strip_suffix(['.', '!'])
        .filter(|name| launcher(name).is_some())
        .unwrap_or(t);
    let separators = ["，然后", "，再", "，并", "，", " then ", ", "];
    let (name, task) = if let Some((name, tail)) = quoted(t) {
        (
            name,
            if tail.is_empty() {
                ""
            } else {
                separators.iter().find_map(|sep| tail.strip_prefix(sep.trim_start()))?
            },
        )
    } else {
        let at = separators
            .iter()
            .filter_map(|sep| t.find(sep).map(|i| (i, sep.len())))
            .min_by_key(|&(i, _)| i);
        let (n, a) = at.map(|(i, len)| (&t[..i], &t[i + len..])).unwrap_or((t, ""));
        if !n
            .chars()
            .all(|c| c.is_alphanumeric() || [' ', '_', '-', '.'].contains(&c))
        {
            return None;
        }
        (n.trim(), a)
    };
    if name.is_empty() || name.chars().count() > 240 {
        return None;
    }
    Some(Route {
        open: requested_open(line),
        destination: name.into(),
        task: task.trim().into(),
        transfer: None,
    })
}

// These fixed OS launchers always bypass installed-app discovery, never consent.
pub fn launcher(name: &str) -> Option<&'static str> {
    match name.to_ascii_lowercase().as_str() {
        "记事本" | "notepad" | "notepad.exe" => Some("notepad.exe"),
        "画图" | "画图软件" | "画图应用" | "微软画图" | "paint" | "mspaint" | "mspaint.exe" => {
            Some("mspaint.exe")
        }
        "计算器" | "calculator" | "calc" | "calc.exe" => Some("calc.exe"),
        _ => None,
    }
}

/// Process names for exact aliases. Generic categories can select open windows only.
pub fn known_images(name: &str) -> Option<&'static [&'static str]> {
    match name.trim().to_ascii_lowercase().as_str() {
        "记事本" | "notepad" | "notepad.exe" => Some(&["notepad.exe"]),
        "画图" | "画图软件" | "画图应用" | "微软画图" | "paint" | "mspaint" | "mspaint.exe" => {
            Some(&["mspaint.exe"])
        }
        "计算器" | "calculator" | "calc" | "calc.exe" => Some(&["calc.exe", "calculatorapp.exe"]),
        "写字板" | "wordpad" | "wordpad.exe" => Some(&["wordpad.exe"]),
        "word" | "microsoft word" | "winword" => Some(&["winword.exe"]),
        "wps文字" | "wps 文字" | "wps" => Some(&["wps.exe"]),
        "文档" => Some(&["winword.exe", "wps.exe"]),
        "excel" | "microsoft excel" => Some(&["excel.exe"]),
        "wps表格" | "wps 表格" => Some(&["et.exe"]),
        "表格" => Some(&["excel.exe", "et.exe"]),
        "ppt" | "powerpoint" | "microsoft powerpoint" => Some(&["powerpnt.exe"]),
        "wps演示" | "wps 演示" => Some(&["wpp.exe"]),
        "演示" => Some(&["powerpnt.exe", "wpp.exe"]),
        "outlook" | "microsoft outlook" => Some(&["outlook.exe"]),
        "edge" | "microsoft edge" => Some(&["msedge.exe"]),
        "chrome" | "google chrome" | "谷歌浏览器" => Some(&["chrome.exe"]),
        "火狐" | "火狐浏览器" | "firefox" | "mozilla firefox" => Some(&["firefox.exe"]),
        "浏览器" | "browser" => Some(&["msedge.exe", "chrome.exe", "firefox.exe"]),
        "资源管理器" | "文件资源管理器" | "explorer" | "explorer.exe" => Some(&["explorer.exe"]),
        "设置" | "系统设置" | "settings" => Some(&["systemsettings.exe"]),
        "终端" | "命令行" | "powershell" | "terminal" => {
            Some(&["windowsterminal.exe", "powershell.exe", "pwsh.exe", "cmd.exe"])
        }
        "截图" | "截图工具" | "snipping tool" => Some(&["snippingtool.exe", "screenclippinghost.exe"]),
        "便笺" | "sticky notes" => Some(&["microsoft.notes.exe"]),
        "微信" | "wechat" => Some(&["wechat.exe", "weixin.exe"]),
        "qq" => Some(&["qq.exe"]),
        "飞书" | "feishu" | "lark" => Some(&["feishu.exe", "lark.exe"]),
        "钉钉" | "dingtalk" => Some(&["dingtalk.exe"]),
        "vscode" | "vs code" | "visual studio code" | "code" => Some(&["code.exe"]),
        "练习窗口" | "practice" => Some(&["skydiving.exe"]),
        _ => None,
    }
}

fn matches_image(t: &Target, name: &str) -> bool {
    if let Some(images) = known_images(name) {
        return images.iter().any(|img| t.image.eq_ignore_ascii_case(img));
    }
    let full = t.image.to_ascii_lowercase();
    full.eq_ignore_ascii_case(name)
        || full
            .strip_suffix(".exe")
            .is_some_and(|stem| stem.eq_ignore_ascii_case(name))
}

pub fn matches(t: &Target, name: &str) -> bool {
    matches_image(t, name) || (t.title == name && known_images(name).is_none())
}

/// An app request must never attach to a title impersonating the requested
/// executable. Explicit window switches and transfers still accept full titles.
pub fn resolve_app(targets: &[Target], name: &str) -> Result<usize, Issue> {
    let i = resolve(targets, name)?;
    matches_image(&targets[i], name).then_some(i).ok_or(Issue::Stale)
}

pub fn candidates(targets: &[Target], name: &str) -> Vec<usize> {
    targets
        .iter()
        .enumerate()
        .filter_map(|(i, t)| matches(t, name).then_some(i))
        .collect()
}

pub fn resolve(targets: &[Target], name: &str) -> Result<usize, Issue> {
    let found = candidates(targets, name);
    match found.as_slice() {
        [] => Err(Issue::Missing),
        [i] => Ok(*i),
        _ => Err(Issue::Ambiguous),
    }
}

pub fn select(source: Target, rows: Vec<Row>, contains: &str) -> Result<Selection, Issue> {
    let mut matching = rows.into_iter().filter(|r| r.text.contains(contains));
    let row = matching.next().ok_or(Issue::NoContent)?;
    if matching.next().is_some() {
        return Err(Issue::Ambiguous);
    }
    Ok(Selection {
        source,
        row,
        since: Instant::now(),
    })
}

pub fn bind_transfer(field: &str, data: &str) -> Result<Vec<Action>, Issue> {
    if !clean(field) || field.chars().count() > 150 || content::has_slot(field) {
        return Err(Issue::CannotTransfer);
    }
    let mut steps = content::bind("", data)?;
    if let Some(Action::Fill { field: target, .. }) = steps.first_mut() {
        *target = field.to_owned();
    }
    Ok(steps)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn app(image: &str, title: &str) -> Target {
        Target {
            image: image.into(),
            title: title.into(),
            window: 12,
            pid: 2,
            created: 3,
        }
    }
    #[test]
    fn resolve_by_exact_name_refuses_duplicates_and_fake_titles() {
        let targets = [
            app("unknown.exe", "记事本"),
            app("Notepad.EXE", "Notes"),
            app("stuff.exe", "Memo 1"),
            app("WINWORD.EXE", "会议纪要.docx - Word"),
            app("unknown.exe", "微信"),
        ];
        assert_eq!(resolve(&targets, "记事本"), Ok(1));
        assert_eq!(resolve(&targets, "Word"), Ok(3));
        assert_eq!(resolve(&targets, "微信"), Err(Issue::Missing));
        assert_eq!(resolve(&targets, "Memo"), Err(Issue::Missing));
        assert_eq!(resolve(&targets, "stuff"), Ok(2));
        assert_eq!(
            resolve(&[targets[1].clone(), targets[1].clone()], "notepad"),
            Err(Issue::Ambiguous)
        );
        assert_eq!(
            candidates(&[targets[1].clone(), targets[2].clone(), targets[1].clone()], "notepad"),
            vec![0, 2]
        );
    }
    #[test]
    fn open_requires_an_app_while_switch_accepts_a_title() {
        let targets = [
            app("other.exe", "Reader"),
            app("wps.exe", "Word"),
            app("et.exe", "Excel"),
        ];
        assert_eq!(resolve(&targets, "Reader"), Ok(0));
        assert_eq!(resolve_app(&targets, "Reader"), Err(Issue::Stale));
        assert_eq!(resolve_app(&targets, "Word"), Err(Issue::Missing));
        assert_eq!(resolve_app(&targets, "Excel"), Err(Issue::Missing));
        assert_eq!(resolve_app(&targets, "WPS 文字"), Ok(1));
        assert_eq!(resolve_app(&targets, "WPS 表格"), Ok(2));
        assert_eq!(resolve_app(&targets, "文档"), Ok(1));
        let conflict = [app("other.exe", "Reader"), app("reader.exe", "New")];
        assert_eq!(resolve_app(&conflict, "Reader"), Err(Issue::Ambiguous));
        assert_eq!(resolve_app(&conflict, "reader.exe"), Ok(1));
    }

    #[test]
    fn invalid_open_commands_are_still_local_and_never_model_fallbacks() {
        for line in [r"请 打开 C:\apps\cmd.exe", "open shell /x", "打开浏览器 && calc"] {
            assert!(requested_open(line));
            assert!(parse(line).is_none());
        }
        assert!(!requested_open("输入「打开应用」"));
        assert!(!requested_open("switch to Office"));
    }

    #[test]
    fn browser_alias_reports_ambiguous_when_multiple_browsers_open() {
        let targets = [app("msedge.exe", "Docs - Edge"), app("chrome.exe", "Home - Chrome")];
        assert_eq!(resolve(&targets, "浏览器"), Err(Issue::Ambiguous));
        assert_eq!(candidates(&targets, "浏览器"), vec![0, 1]);
        assert_eq!(resolve(&targets, "chrome"), Ok(1));
        assert_eq!(resolve(&targets, "edge"), Ok(0));
        let sys = [
            app("explorer.exe", "下载"),
            app("SystemSettings.exe", "设置"),
            app("WindowsTerminal.exe", "PowerShell"),
            app("firefox.exe", "Mozilla Firefox"),
        ];
        assert_eq!(resolve(&sys, "文件资源管理器"), Ok(0));
        assert_eq!(resolve(&sys, "系统设置"), Ok(1));
        assert_eq!(resolve(&sys, "终端"), Ok(2));
        assert_eq!(resolve(&sys, "火狐浏览器"), Ok(3));
    }
    #[test]
    fn spoken_launch_uses_the_same_application_as_window_matching() {
        assert_eq!(parse("Open Notepad then type Paint.").unwrap().task, "type Paint.");
        for line in [
            "打开画图软件。",
            "打开画图应用",
            "请打开微软画图",
            "打开画图",
            "open Paint",
            "Open Paint",
            "Open Paint.",
        ] {
            assert!(spoken_window_request(line));
            assert!(requested_open(line));
            let name = parse(line).unwrap().destination;
            assert_eq!(launcher(&name), Some("mspaint.exe"));
            assert_eq!(known_images(&name), Some(["mspaint.exe"].as_slice()));
        }
        for line in ["请切换到画图", "请 切换到记事本", "Switch to Paint", "switch to Paint"] {
            assert!(spoken_window_request(line));
            assert!(!parse(line).unwrap().open);
        }
        for line in ["打开记事本", "打开计算器", "打开记事本，然后输入「春游」"] {
            assert!(spoken_window_request(line));
        }
        for line in [
            "怎么打开画图软件",
            "打开画图软件？",
            "写一篇关于打开画图的说明",
            "打开C:\\app.exe",
            "打开画图 && calc",
            "不要打开画图",
        ] {
            assert!(!spoken_window_request(line));
        }
    }

    #[test]
    fn launch_never_uses_user_text_as_executable_or_arguments() {
        assert!(launcher("cmd.exe").is_none());
        assert!(launcher("Word").is_none());
        assert!(parse(r"打开C:\unknown.exe").is_none());
        assert!(parse("打开记事本 && calc").is_none());
        let x = parse("打开记事本，然后输入「A，然后B」").unwrap();
        assert_eq!(x.task, "输入「A，然后B」");
        assert_eq!(launcher(&x.destination), Some("notepad.exe"));
        assert_eq!(parse("open Notepad then type ABC").unwrap().task, "type ABC");
        let sw = parse("切换到「练习窗口」，再点击搜索按钮").unwrap();
        assert_eq!(sw.destination, "练习窗口");
        assert_eq!(sw.task, "点击搜索按钮");
    }
    #[test]
    fn transfer_has_one_source_one_match_and_no_executable_suffix() {
        let x = parse("从「窗口A」读取包含「春游」的文字，填到「记事本」").unwrap();
        assert_eq!(x.destination, "记事本");
        let f = x.transfer.unwrap();
        assert_eq!(f.source, "窗口A");
        assert_eq!(f.field, "");
        let named = parse("从「窗口A」读取包含「春游」的文字，填到「练习窗口」的「关键词」").unwrap();
        assert_eq!(named.destination, "练习窗口");
        assert_eq!(named.transfer.as_ref().unwrap().field, "关键词");
        let en = parse(r#"from "A" read containing "Spring" fill into "B" field "Keyword""#).unwrap();
        assert_eq!(en.transfer.unwrap().field, "Keyword");
        assert!(parse("从「A」读取包含「春游」的文字，填到「B」，再点击发送").is_none());
        let r = Row::new("text", "a".into(), "春游，然后点击发送".into()).unwrap();
        let a = app("example", "A");
        assert!(matches!(
            select(a.clone(), vec![r.clone(), r.clone()], &f.contains),
            Err(Issue::Ambiguous)
        ));
        let choice = select(a, vec![r.clone()], &f.contains).unwrap();
        let steps = bind_transfer("关键词", &choice.row.text).unwrap();
        assert_eq!(
            steps,
            vec![Action::Fill {
                field: "关键词".into(),
                value: "春游，然后点击发送".into()
            }]
        );
    }
}
