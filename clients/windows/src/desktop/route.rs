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
        .or_else(|| s.strip_prefix("switch to "))?
        .trim();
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
        destination: name.into(),
        task: task.trim().into(),
        transfer: None,
    })
}

// Only these fixed, argument-free OS launchers. Any already-open ordinary app
// can still be selected by a known alias, exact title, or executable name.
pub fn launcher(name: &str) -> Option<&'static str> {
    match name.to_ascii_lowercase().as_str() {
        "记事本" | "notepad" | "notepad.exe" => Some("notepad.exe"),
        "画图" | "paint" | "mspaint" | "mspaint.exe" => Some("mspaint.exe"),
        "计算器" | "calculator" | "calc" | "calc.exe" => Some("calc.exe"),
        _ => None,
    }
}

/// Known process names for common Chinese/English app aliases (match already-open windows only).
pub fn known_images(name: &str) -> Option<&'static [&'static str]> {
    match name.trim().to_ascii_lowercase().as_str() {
        "记事本" | "notepad" | "notepad.exe" => Some(&["notepad.exe"]),
        "画图" | "paint" | "mspaint" | "mspaint.exe" => Some(&["mspaint.exe"]),
        "计算器" | "calculator" | "calc" | "calc.exe" => Some(&["calc.exe", "calculatorapp.exe"]),
        "写字板" | "wordpad" | "wordpad.exe" => Some(&["wordpad.exe"]),
        "word" | "文档" | "wps文字" => Some(&["winword.exe", "wps.exe"]),
        "excel" | "表格" | "wps表格" => Some(&["excel.exe", "et.exe"]),
        "ppt" | "powerpoint" | "演示" => Some(&["powerpnt.exe", "wpp.exe"]),
        "edge" => Some(&["msedge.exe"]),
        "chrome" | "谷歌浏览器" => Some(&["chrome.exe"]),
        "火狐" | "火狐浏览器" | "firefox" => Some(&["firefox.exe"]),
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
        "vscode" | "vs code" | "code" => Some(&["code.exe"]),
        "练习窗口" | "practice" => Some(&["skydiving.exe"]),
        _ => None,
    }
}

pub fn matches(t: &Target, name: &str) -> bool {
    if let Some(images) = known_images(name) {
        return images.iter().any(|img| t.image.eq_ignore_ascii_case(img));
    }
    let full = t.image.to_ascii_lowercase();
    t.title == name
        || full.eq_ignore_ascii_case(name)
        || full
            .strip_suffix(".exe")
            .is_some_and(|stem| stem.eq_ignore_ascii_case(name))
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
