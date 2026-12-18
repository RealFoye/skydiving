//! Editable suggestions only. Never dispatch sites or keywords directly
//! from natural language, selected text, page results or other lanes.
use super::{Address, MAX_TOPICS, Output, Source, clean, valid_query};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Suggestion {
    pub source: Option<Source>,
    pub site: String,
    pub queries: Vec<String>,
    pub output: Output,
    pub browser: bool,
    pub clarify: bool,
}

fn has(s: &str, keys: &[&str]) -> bool {
    keys.iter().any(|w| s.contains(w))
}

// Preserve byte offsets while hiding quoted phrases from the grammar.
fn mask(s: &str) -> (String, bool) {
    let mut out = String::with_capacity(s.len());
    let mut close = None;
    let mut prior = ' ';
    let mut ok = true;
    for ch in s.chars() {
        if let Some(end) = close {
            if ch == end {
                close = None;
            }
            out.push_str(&"_".repeat(ch.len_utf8()));
        } else {
            close = match ch {
                '「' => Some('」'),
                '『' => Some('』'),
                '“' => Some('”'),
                '‘' => Some('’'),
                '"' => Some('"'),
                '\'' if !prior.is_ascii_alphanumeric() => Some('\''),
                '」' | '』' | '”' | '’' => {
                    ok = false;
                    None
                }
                _ => None,
            };
            if close.is_some() {
                out.push_str(&"_".repeat(ch.len_utf8()));
            } else {
                out.push(ch.to_ascii_lowercase());
            }
        }
        prior = ch;
    }
    (out, ok && close.is_none())
}

const SEARCH: &[&str] = &[
    "搜尋一下",
    "搜尋",
    "檢索",
    "查詢",
    "搜索一下",
    "搜索",
    "搜寻",
    "搜一下",
    "检索",
    "查询",
    "查找",
    "查一下",
    "查一查",
    "找一找",
    "找一下",
    "搜一搜",
    "搜",
    "查",
    "search for ",
    "search ",
    "look up ",
    "find ",
];
const WRITE: &[&str] = &[
    "寫",
    "記到",
    "儲存",
    "写",
    "整理",
    "汇总",
    "做成",
    "记到",
    "记录",
    "放进",
    "放入",
    "放到",
    "存为",
    "保存",
    "生成",
    "创建",
    "新建",
    "起草",
    "做一",
    "write ",
    "put ",
    "draft ",
    "make ",
    "save ",
    "create ",
    "combine ",
    "compile ",
    "collect ",
    "record ",
    "summarize ",
];
const SITE: &[&str] = &[
    "网站",
    "網站",
    "官網",
    "站內",
    "on this school's website",
    "on this school’s website",
    "官网",
    "官方网站",
    "本站",
    "站内",
    "本网站",
    "当前网站",
    "网站里",
    "原站",
    "该网站",
    "网站上",
    "这个站点",
    "当前站点",
    "该站点",
    "search this website for ",
    "search this site for ",
    "这个网站",
    "official site",
    "official website",
    "on this website",
    "current website",
    "on this site",
    "on the site",
    "site search",
    "school website",
    "https://",
    "http://",
];

fn markers(s: &str, choices: &[&str]) -> Vec<(usize, usize)> {
    let mut end = 0;
    let mut out = Vec::new();
    for (i, _) in s.char_indices() {
        if i < end {
            continue;
        }
        if let Some(word) = choices.iter().find(|w| s[i..].starts_with(**w)) {
            if word.is_ascii() && s[..i].ends_with(|c: char| c.is_ascii_alphabetic()) {
                continue;
            }
            if matches!(*word, "搜索" | "搜尋" | "检索" | "檢索")
                && ["结果", "結果", "框", "栏", "按钮"]
                    .iter()
                    .any(|term| s[i + word.len()..].starts_with(term))
            {
                end = i + word.len();
                continue;
            }
            if *word == "查" && s[..i].ends_with(['检', '调', '复', '审', '排', '核', '查']) {
                continue;
            }
            end = i + word.len();
            out.push((i, end));
        }
    }
    out
}

fn engine(s: &str) -> Option<Source> {
    if has(s, &["百度", "baidu"]) {
        Some(Source::Baidu)
    } else if has(s, &["必应", "必應", "bing"]) {
        Some(Source::Bing)
    } else if has(s, &["谷歌", "google"]) {
        Some(Source::Google)
    } else {
        None
    }
}

fn destination(s: &str) -> Option<Output> {
    if markers(s, WRITE).is_empty() {
        return None;
    }
    let word = has(s, &["word", "docx"]);
    let text = has(s, &["txt", "纯文本", "文本文件", "text file", "text document"]);
    if word && !text {
        Some(Output::Word)
    } else if text && !word {
        Some(Output::Text)
    } else if word
        || has(
            s,
            &[
                "文档", "文件", "文章", "报告", "笔记", "草稿", "纪要", "document", "report", "notes", "draft", "file",
            ],
        )
    {
        Some(Output::Draft)
    } else {
        None
    }
}

fn explicit_site(line: &str, m: &str) -> Option<String> {
    let start = m.find("https://")?;
    let token = line[start..]
        .split(|c: char| !c.is_ascii() || c.is_whitespace() || matches!(c, ',' | ';' | '"' | '\'' | '<' | '>'))
        .next()?;
    if m.matches("://").count() != 1 {
        return None;
    }
    Some(Address::parse(token).ok()?.text())
}

fn separators(s: &str) -> &str {
    s.trim_matches(|c: char| c.is_whitespace() || " ，,、;；。！？!?：:".contains(c))
}
fn normalize(s: &str) -> Option<String> {
    let text = separators(s);
    let mut query = text;
    for (open, close) in [
        ('「', '」'),
        ('『', '』'),
        ('“', '”'),
        ('‘', '’'),
        ('"', '"'),
        ('\'', '\''),
    ] {
        if let Some(q) = text.strip_prefix(open) {
            query = q.strip_suffix(close)?.trim();
            break;
        }
    }
    if has(query, &["「", "」", "『", "』", "“", "”", "‘", "’", "\""]) || !valid_query(query) {
        return None;
    }
    Some(query.to_owned())
}

fn collect(part: &str, followed_by_search: bool, split_list: bool, topics: &mut Vec<String>) -> Option<()> {
    let mut span = separators(part);
    let (m, _) = mask(span);
    let writes = markers(&m, WRITE);
    if let Some((i, _)) = writes.first() {
        span = separators(&span[..*i]);
    }
    for _ in 0..3 {
        if !followed_by_search && writes.is_empty() {
            break;
        }
        let lower = span.to_ascii_lowercase();
        if let Some(suffix) = [
            " and then",
            " then",
            " and",
            "再百度",
            "再必应",
            "再必應",
            "再谷歌",
            "最后",
            "然后再",
            "接着再",
            "先把结果",
            "把结果也",
            "把两次结果",
            "把结果",
            "将结果",
            "后再",
            "再",
            "然后",
            "接着",
            "同时",
            "并且",
            "并",
            "也",
            "后",
        ]
        .into_iter()
        .find(|suffix| lower.ends_with(suffix))
        {
            span = separators(&span[..span.len() - suffix.len()]);
        } else {
            break;
        }
    }
    let (m, _) = mask(span);
    if let Some((before, _)) = m.split_once(" for ")
        && (engine(before).is_some() || has(before, SITE) || before.contains("website"))
    {
        span = span[before.len() + 5..].trim();
    } else if m.starts_with("for ") {
        span = span[4..].trim();
    }
    for lead in ["关键词为", "关键词是", "关键词", "關鍵詞", "关键字"] {
        if let Some(rest) = span.strip_prefix(lead) {
            span = separators(rest);
            break;
        }
    }
    for end in [
        " on this school's website",
        " on this school’s website",
        " on the official website",
        " on the official site",
        " on this website",
        " on this site",
    ] {
        if span.to_ascii_lowercase().ends_with(end) {
            span = separators(&span[..span.len() - end.len()]);
            break;
        }
    }
    let (m, _) = mask(span);
    let mut begin = 0;
    for (i, _) in m.char_indices() {
        if i < begin {
            continue;
        }
        let Some(join) = ["、", "以及", " and ", "，", ",", "和", "与"]
            .into_iter()
            .find(|s| m[i..].starts_with(s))
        else {
            continue;
        };
        if i == begin {
            return None;
        }
        // Only use 和/与 between quoted terms or single-character topics.
        if !split_list
            && matches!(join, "和" | "与")
            && !(m[..i].ends_with('_') && m[i + join.len()..].starts_with('_'))
            && !(m[begin..i].chars().count() == 1 && m[i + join.len()..].chars().count() == 1)
        {
            continue;
        }
        topics.push(normalize(&span[begin..i])?);
        begin = i + join.len();
    }
    topics.push(normalize(&span[begin..])?);
    Some(())
}

/// Recognize explicit site search or search followed by writing. Ordinary
/// web searches and plain drafting requests retain their existing route.
pub fn suggest(line: &str) -> Option<Suggestion> {
    if line.len() > 16_000 {
        return None;
    }
    let (original_mask, balanced) = mask(line);
    // Treat a browser name as a browser, never as a search provider.
    // Keep byte offsets for slicing the original text.
    let mut m = original_mask.clone();
    for browser in ["谷歌浏览器", "google chrome"] {
        m = m.replace(browser, &"_".repeat(browser.len()));
    }
    let searches = markers(&m, SEARCH);
    let (head, after) = *searches.first()?;
    let prefix = &m[..head];
    if has(
        prefix,
        &[
            "输入",
            "键入",
            "内容是",
            "内容为",
            "消息是",
            "正文为",
            "literal text",
            "type the words",
        ],
    ) && !has(prefix, &["然后", "接着", "之后", "再", "then"])
    {
        return None;
    }
    let site = has(prefix, SITE) || (engine(prefix).is_none() && has(&m, SITE));
    let output = destination(&m);
    if !site && output.is_none() {
        return None;
    }
    let output = output.unwrap_or(Output::Preview);
    let mut selected = engine(prefix);
    let tail = &m[after..];
    if tail.starts_with("baidu for ") || tail.starts_with("bing for ") || tail.starts_with("google for ") {
        selected = engine(tail.split_once(" for ")?.0);
    }
    let address = explicit_site(line, &m).unwrap_or_default();
    let browser = has(
        &original_mask,
        &[
            "chrome",
            "edge 浏览器",
            "microsoft edge",
            "in edge ",
            "用edge",
            "用 edge",
            "火狐",
            "浏览器窗口",
            "原来的浏览器",
            "原标签",
            "current tab",
            "safari",
            "firefox",
            "谷歌浏览器",
            "原窗口",
            "原浏览器",
            "当前窗口",
            "登录",
            "登陆",
            "cookie",
            "signed in",
            "logged in",
            "current window",
        ],
    );
    let engines = [["百度", "baidu"], ["必应", "bing"], ["谷歌", "google"]]
        .iter()
        .filter(|keys| has(prefix, keys.as_slice()))
        .count();
    // 分别搜 is a list instruction. A separate 别搜 must still veto it.
    let constraints = m.replace("分别", "分_");
    let mut clarify = engines > 1
        || (has(&m, &["word", "docx"]) && has(&m, &["txt", "纯文本", "text file"]))
        || has(
            &constraints,
            &[
                "不要",
                "不许",
                "别搜",
                "别查",
                "别找",
                "别用",
                "取消",
                "已有",
                "现有",
                "旧的",
                "删除",
                "清空",
                "替换",
                "不必",
                "不用",
                "do not ",
                "don't ",
                "cancel ",
                "existing word",
                "delete ",
                "overwrite ",
            ],
        )
        || !balanced
        || !clean(line)
        || line.chars().count() > 2000
        || (site && selected.is_some())
        || (m.contains("://") && address.is_empty())
        || has(
            &m,
            &[
                "找不到就",
                "否则",
                "发给",
                "发送给",
                "上传",
                "发布",
                "转发",
                "覆盖",
                "追加到",
                "已有文档",
                "原有文档",
                "登录后",
                "粘贴到",
                "existing document",
                "existing file",
                "email ",
                "send to ",
                "post to ",
                "upload ",
                "append to ",
                " or search ",
            ],
        );
    let mut queries = Vec::new();
    for (i, &(_, end)) in searches.iter().enumerate() {
        let next = searches.get(i + 1).map_or(line.len(), |p| p.0);
        let mut part = &line[end..next];
        // A short colloquial verb can take 下. Keep it in calendar terms.
        if matches!(&line[searches[i].0..end], "查" | "搜")
            && let Some(rest) = part.strip_prefix('下')
            && !rest.starts_with([
                '周', '学', '月', '年', '午', '一', '个', '载', '半', '旬', '届', '班', '雨',
            ])
        {
            part = rest;
        }
        let piece = &m[end..next];
        let piece = if i == 0 {
            ["baidu for ", "bing for ", "google for "]
                .into_iter()
                .find_map(|prefix| piece.strip_prefix(prefix))
                .unwrap_or(piece)
        } else {
            piece
        };
        if i + 1 < searches.len()
            && (has(piece, SITE)
                || [
                    ("百度", Source::Baidu),
                    ("baidu", Source::Baidu),
                    ("必应", Source::Bing),
                    ("必應", Source::Bing),
                    ("bing", Source::Bing),
                    ("谷歌", Source::Google),
                    ("google", Source::Google),
                ]
                .iter()
                .any(|(name, id)| piece.contains(name) && selected != Some(*id)))
        {
            clarify = true;
        }
        let list = searches.len() == 1 && has(&m, &["依次", "分别", "分別", "逐项", "逐个", "each of", "separately"]);
        if collect(part, i + 1 < searches.len(), list, &mut queries).is_none() {
            clarify = true;
        }
    }
    if queries.is_empty() || queries.len() > MAX_TOPICS || clarify {
        queries.clear();
        clarify = true;
    }
    Some(Suggestion {
        source: if site {
            Some(Source::Site)
        } else if clarify {
            None
        } else {
            selected
        },
        site: address,
        queries,
        output,
        browser,
        clarify,
    })
}
