//! Bounded static markup reader. No browser, script execution, page
//! navigation or subresource loads. Reject unknown result structures.
use super::{Address, Entry, Form, MAX_HTML, Problem, Source, clean};
use std::collections::BTreeMap;
const BAD: Problem = Problem::WrongPage;

struct Node {
    tag: String,
    attrs: BTreeMap<String, String>,
    hidden: bool,
    start: usize,
    end: usize,
    until: usize,
}
impl Node {
    fn attr(&self, key: &str) -> &str {
        self.attrs.get(key).map_or("", String::as_str)
    }
    fn has(&self, key: &str) -> bool {
        self.attrs.contains_key(key)
    }
    fn class(&self, labels: &[&str]) -> bool {
        self.attr("class")
            .split_ascii_whitespace()
            .any(|word| labels.iter().any(|k| k.eq_ignore_ascii_case(word)))
    }
    fn hides(&self) -> bool {
        let style = self.attr("style").to_ascii_lowercase().replace(char::is_whitespace, "");
        matches!(
            self.tag.as_str(),
            "head"
                | "title"
                | "template"
                | "script"
                | "noscript"
                | "iframe"
                | "svg"
                | "math"
                | "canvas"
                | "style"
                | "nav"
                | "footer"
                | "aside"
                | "object"
                | "textarea"
                | "dialog"
                | "select"
        ) || self.has("hidden")
            || self.has("inert")
            || self.attr("aria-hidden").eq_ignore_ascii_case("true")
            || self.attr("type").eq_ignore_ascii_case("hidden")
            || [
                "display:none",
                "visibility:hidden",
                "opacity:0",
                "font-size:0",
                "content-visibility:hidden",
            ]
            .iter()
            .any(|s| style.contains(s))
            || self.class(&[
                "ad",
                "ads",
                "ad-item",
                "sponsored",
                "banner",
                "sr-only",
                "hide",
                "hidden",
                "visually-hidden",
                "b_ad",
                "ec-tuiguang",
            ])
    }
    fn interactive(&self) -> bool {
        self.attrs.keys().any(|a| {
            a.starts_with("on")
                || matches!(
                    a.as_str(),
                    "form"
                        | "formaction"
                        | "formmethod"
                        | "formenctype"
                        | "formtarget"
                        | "target"
                        | "download"
                        | "actiontype"
                        | "ping"
                )
        })
    }
}

struct Document {
    nodes: Vec<Node>,
    text: String,
}

fn decode(raw: &str) -> Result<String, Problem> {
    let mut rest = raw;
    let mut text = String::new();
    while let Some((head, tail)) = rest.split_once('&') {
        text.push_str(head);
        let Some(n) = tail.as_bytes().iter().take(14).position(|&b| b == b';') else {
            text.push('&');
            rest = tail;
            continue;
        };
        let token = &tail[..n];
        let c = match token {
            "amp" | "AMP" => '&',
            "lt" | "LT" => '<',
            "gt" | "GT" => '>',
            "quot" | "QUOT" => '"',
            "apos" => '\'',
            "nbsp" => ' ',
            "mdash" => '—',
            "ndash" => '–',
            "hellip" => '…',
            "middot" => '·',
            "ldquo" => '“',
            "rdquo" => '”',
            "lsquo" => '‘',
            "rsquo" => '’',
            v if v.starts_with('#') => {
                let num = if v.starts_with("#x") || v.starts_with("#X") {
                    u32::from_str_radix(&v[2..], 16)
                } else {
                    v[1..].parse()
                };
                char::from_u32(num.map_err(|_| BAD)?).ok_or(BAD)?
            }
            _ => {
                text.push('&');
                rest = tail;
                continue;
            }
        };
        text.push(c);
        rest = &tail[n + 1..];
    }
    text.push_str(rest);
    Ok(text)
}

fn scan_tag(input: &str) -> Result<(&str, &str), Problem> {
    let mut quote = None;
    for (i, ch) in input.char_indices() {
        if i > 16_384 {
            return Err(Problem::Limit);
        }
        if let Some(end) = quote {
            if ch == end {
                quote = None;
            }
        } else if ch == '>' {
            return Ok((&input[..i], &input[i + 1..]));
        } else if matches!(ch, '\'' | '"') {
            quote = Some(ch);
        } else if ch == '<' {
            return Err(BAD);
        }
    }
    Err(BAD)
}

fn attrs(mut rest: &str) -> Result<BTreeMap<String, String>, Problem> {
    let mut map = BTreeMap::new();
    rest = rest.trim_start();
    while !rest.is_empty() {
        if map.len() >= 72 {
            return Err(Problem::Limit);
        }
        let n = rest.find(|c: char| c.is_whitespace() || c == '=').unwrap_or(rest.len());
        if n == 0
            || n > 100
            || !rest[..n]
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_:.".contains(&b))
        {
            return Err(BAD);
        }
        let key = rest[..n].to_ascii_lowercase();
        rest = rest[n..].trim_start();
        let mut value = "";
        if let Some(tail) = rest.strip_prefix('=') {
            rest = tail.trim_start();
            if rest.starts_with(['\'', '"']) {
                let close = rest.chars().next().ok_or(BAD)?;
                (value, rest) = rest[1..].split_once(close).ok_or(BAD)?;
                if !rest.is_empty() && !rest.starts_with(char::is_whitespace) {
                    return Err(BAD);
                }
            } else {
                let n = rest.find(char::is_whitespace).unwrap_or(rest.len());
                (value, rest) = rest.split_at(n);
                if value.is_empty() || value.contains(['\x60', '"', '\'', '<', '>', '=']) {
                    return Err(BAD);
                }
            }
            rest = rest.trim_start();
        }
        if map.insert(key, decode(value)?).is_some() {
            return Err(BAD);
        }
    }
    Ok(map)
}

fn block(tag: &str) -> bool {
    matches!(
        tag,
        "p" | "div"
            | "article"
            | "h1"
            | "h2"
            | "h3"
            | "h4"
            | "br"
            | "main"
            | "li"
            | "ul"
            | "ol"
            | "header"
            | "section"
            | "table"
    )
}

impl Document {
    fn close(&mut self, i: usize) {
        let end = self.nodes.len();
        let n = &mut self.nodes[i];
        n.end = self.text.len();
        n.until = end;
        if !n.hidden && block(&n.tag) {
            self.text.push(' ');
        }
    }
    fn read(input: &str) -> Result<Self, Problem> {
        if input.len() > MAX_HTML {
            return Err(Problem::Limit);
        }
        if input.contains(['\0', '\u{fffd}', '\u{fffe}', '\u{ffff}']) {
            return Err(BAD);
        }
        let lower = input.to_ascii_lowercase();
        let mut result = Self {
            nodes: Vec::new(),
            text: String::new(),
        };
        let mut open = Vec::<usize>::new();
        let mut rest = input.trim_start_matches('\u{feff}');
        while !rest.is_empty() {
            let hidden = open.last().is_some_and(|&i| result.nodes[i].hidden);
            if !rest.starts_with('<') {
                let n = rest.find('<').unwrap_or(rest.len());
                if !hidden {
                    result.text.push_str(&decode(&rest[..n])?);
                }
                rest = &rest[n..];
                continue;
            }
            if let Some(comment) = rest.strip_prefix("<!--") {
                rest = comment.split_once("-->").ok_or(BAD)?.1;
                continue;
            }
            let (raw, tail) = scan_tag(&rest[1..])?;
            rest = tail;
            let raw = raw.trim_end();
            if raw.eq_ignore_ascii_case("!doctype html") {
                continue;
            }
            if let Some(name) = raw.strip_prefix('/') {
                let index = open.pop().ok_or(BAD)?;
                if !result.nodes[index].tag.eq_ignore_ascii_case(name) {
                    return Err(BAD);
                }
                result.close(index);
                continue;
            }
            if result.nodes.len() >= 16_000 || open.len() >= 72 {
                return Err(Problem::Limit);
            }
            let closed = raw.ends_with('/');
            let raw = raw.strip_suffix('/').unwrap_or(raw);
            let end = raw.find(char::is_whitespace).unwrap_or(raw.len());
            let name = raw[..end].to_ascii_lowercase();
            if name.is_empty() || !name.bytes().all(|b| b.is_ascii_alphanumeric() || b"-:".contains(&b)) {
                return Err(BAD);
            }
            let attributes = attrs(&raw[end..])?;
            let void = matches!(
                name.as_str(),
                "area"
                    | "base"
                    | "br"
                    | "col"
                    | "embed"
                    | "hr"
                    | "img"
                    | "input"
                    | "link"
                    | "meta"
                    | "param"
                    | "source"
                    | "track"
                    | "wbr"
            );
            let raw_text = matches!(
                name.as_str(),
                "script" | "style" | "textarea" | "title" | "iframe" | "noscript"
            );
            if closed
                && !void
                && !matches!(
                    name.as_str(),
                    "svg" | "path" | "use" | "circle" | "rect" | "line" | "polyline" | "polygon" | "g" | "stop"
                )
            {
                return Err(BAD);
            }
            let mut node = Node {
                tag: name,
                attrs: attributes,
                hidden,
                start: 0,
                end: 0,
                until: 0,
            };
            if node.tag == "base"
                || (node.tag == "meta"
                    && (node.attr("http-equiv").trim().eq_ignore_ascii_case("refresh")
                        || (node.has("charset") && !node.attr("charset").trim().eq_ignore_ascii_case("utf-8"))))
            {
                return Err(Problem::Unsafe);
            }
            node.hidden |= node.hides();
            if !node.hidden && block(&node.tag) {
                result.text.push(' ');
            }
            node.start = result.text.len();
            if raw_text {
                let marker = format!("</{}>", node.tag);
                let offset = input.len() - rest.len();
                let n = lower[offset..].find(&marker).ok_or(BAD)?;
                rest = &rest[n + marker.len()..];
            }
            let index = result.nodes.len();
            result.nodes.push(node);
            if void || closed || raw_text {
                result.close(index);
            } else {
                open.push(index);
            }
        }
        // Only the two optional outer end tags may be missing.
        while let Some(i) = open.pop() {
            if !matches!(result.nodes[i].tag.as_str(), "html" | "body") {
                return Err(BAD);
            }
            result.close(i);
        }
        let visible = result.text.to_ascii_lowercase();
        if [
            "enter the captcha",
            "verify you are human",
            "unusual traffic",
            "access denied",
            "please sign in to continue",
            "请输入验证码",
            "请完成安全验证",
            "百度安全验证",
            "请先登录",
            "访问过于频繁",
            "访问异常",
        ]
        .iter()
        .any(|k| visible.contains(k))
        {
            return Err(Problem::WrongPage);
        }
        Ok(result)
    }

    fn shown(&self, n: &Node, limit: usize) -> Option<String> {
        let raw = &self.text[n.start..n.end];
        let text = raw.split_whitespace().collect::<Vec<_>>().join(" ");
        (!text.is_empty() && text.chars().count() <= limit && clean(&text)).then_some(text)
    }
}

const KEYS: &[&str] = &[
    "q",
    "s",
    "query",
    "keyword",
    "keywords",
    "wd",
    "word",
    "search",
    "searchword",
    "searchtext",
    "key",
    "term",
    "text",
];
fn relevant(n: &Node) -> bool {
    n.tag == "input"
        && (n.attr("type").eq_ignore_ascii_case("search")
            || KEYS.contains(&n.attr("name").to_ascii_lowercase().as_str()))
}

pub(super) fn form(input: &str, origin: &Address) -> Result<Form, Problem> {
    let page = Document::read(input)?;
    if page.nodes.iter().any(|n| n.has("form")) {
        return Err(Problem::Unsafe);
    }
    let mut found = None;
    for (i, n) in page.nodes.iter().enumerate() {
        if n.tag != "form" || n.hidden {
            continue;
        }
        let fields = &page.nodes[i + 1..n.until];
        if fields.iter().any(|f| f.tag == "form") {
            return Err(Problem::Unsafe);
        }
        if !fields.iter().any(relevant) {
            continue;
        }
        if found.is_some() {
            return Err(Problem::Ambiguous);
        }
        if n.interactive()
            || !n.attr("method").eq_ignore_ascii_case("get")
            || n.has("enctype")
            || n.has("accept-charset")
            || !n.has("action")
        {
            return Err(Problem::Unsafe);
        }
        let site = origin.form_action(n.attr("action"))?;
        let mut key = None;
        for f in fields {
            if f.interactive() {
                return Err(Problem::Unsafe);
            }
            let ty = f.attr("type").to_ascii_lowercase();
            if matches!(f.tag.as_str(), "input" | "button")
                && !f.has("name")
                && (ty == "submit" || (f.tag == "button" && ty.is_empty()))
            {
                continue;
            }
            if matches!(f.tag.as_str(), "select" | "button" | "textarea" | "object") {
                return Err(Problem::Unsafe);
            }
            if f.tag != "input" {
                continue;
            }
            let name = f.attr("name");
            if key.is_some()
                || f.hidden
                || !matches!(ty.as_str(), "search" | "text" | "")
                || f.has("disabled")
                || f.has("readonly")
                || !f.attr("value").is_empty()
                || !KEYS.contains(&name.to_ascii_lowercase().as_str())
            {
                return Err(Problem::Unsafe);
            }
            key = Some(name.to_owned());
        }
        found = Some(Form {
            site,
            key: key.ok_or(Problem::Unsafe)?,
        });
    }
    found.ok_or(Problem::NoForm)
}

fn result_container(node: &Node, source: Source) -> bool {
    if node.hidden || !matches!(node.tag.as_str(), "article" | "li" | "div" | "section") {
        return false;
    }
    match source {
        Source::Baidu => node.class(&["result", "result-op", "c-container"]),
        Source::Bing => node.class(&["b_algo"]),
        Source::Google => node.class(&["g", "tF2Cxc", "MjjYud"]),
        Source::Site => {
            node.tag == "article"
                || node.class(&[
                    "result",
                    "search-result",
                    "search-item",
                    "result-item",
                    "search-result-item",
                    "search_result",
                    "search_result_item",
                ])
        }
    }
}

fn contains(text: &str, query: &str) -> bool {
    let normalized = |s: &str| s.split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase();
    let q = normalized(query);
    let s = normalized(text);
    s.match_indices(&q).any(|(i, v)| {
        let word = |c: char| c.is_ascii_alphanumeric();
        !(q.starts_with(word) && s[..i].ends_with(word) || q.ends_with(word) && s[i + v.len()..].starts_with(word))
    })
}

pub(super) fn entries(input: &str, query: &str, source: Source) -> Result<Vec<Entry>, Problem> {
    let page = Document::read(input)?;
    let mut rows = Vec::new();
    for (i, n) in page.nodes.iter().enumerate() {
        if !result_container(n, source) {
            continue;
        }
        let inside = &page.nodes[i + 1..n.until];
        if inside.iter().any(|x| result_container(x, source)) {
            continue;
        }
        let mut headings = inside
            .iter()
            .filter(|node| !node.hidden && matches!(node.tag.as_str(), "h2" | "h3" | "h4"));
        let Some(heading) = headings.next() else {
            continue;
        };
        if headings.next().is_some() {
            continue;
        }
        let Some(title) = page.shown(heading, 220) else {
            continue;
        };
        let descriptions = inside.iter().filter(|d| {
            !d.hidden
                && d.start >= heading.end
                && (d.tag == "p"
                    || d.class(&[
                        "snippet",
                        "description",
                        "summary",
                        "abstract",
                        "search-summary",
                        "excerpt",
                        "c-abstract",
                        "VwiC3b",
                        "aCOpRe",
                        "b_lineclamp2",
                        "b_paractl",
                    ])
                    || (source == Source::Baidu
                        && d.attr("class")
                            .split_ascii_whitespace()
                            .any(|k| k.starts_with("content-right_") || k.starts_with("c-abstract_"))))
        });
        for d in descriptions {
            let Some(snippet) = page.shown(d, 560) else {
                continue;
            };
            if snippet.chars().count() < 4
                || snippet == title
                || !(contains(&title, query) || contains(&snippet, query))
            {
                continue;
            }
            let entry = Entry {
                title: title.clone(),
                snippet,
            };
            if !rows.contains(&entry) {
                rows.push(entry);
            }
            break;
        }
        if rows.len() == 3 {
            break;
        }
    }
    if rows.is_empty() {
        return Err(Problem::NoEvidence);
    }
    Ok(rows)
}
