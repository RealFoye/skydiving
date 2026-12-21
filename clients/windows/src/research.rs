//! One user-reviewed public search, with a single ordered result. No model,
//! browser session, file output, command parser or input backend is reachable.
mod html;
mod intent;
#[cfg(windows)]
mod transport;
pub use intent::{Suggestion, suggest};

use crate::{desktop::clean, document};
use std::sync::{
    Arc,
    atomic::{AtomicU8, Ordering::SeqCst},
};
use std::time::{Duration, Instant};

pub const MAX_TOPICS: usize = 4;
const MAX_HTML: usize = 768 * 1024;
pub const BUDGET: Duration = Duration::from_secs(55);
const MAX_REQUEST: Duration = Duration::from_secs(14);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Problem {
    Source,
    Query,
    Limit,
    NoForm,
    Ambiguous,
    Unsafe,
    Network,
    Unsupported,
    NoEvidence,
    Unbound,
    WrongPage,
    Timeout,
    Cancelled,
    Unavailable,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Output {
    Preview,
    Word,
    Text,
    Draft,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Source {
    Baidu,
    Bing,
    Google,
    Site,
}
impl Source {
    pub fn fixed(self) -> Option<&'static str> {
        match self {
            Self::Baidu => Some("https://www.baidu.com/s"),
            Self::Bing => Some("https://www.bing.com/search"),
            Self::Google => Some("https://www.google.com/search"),
            Self::Site => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Address {
    host: String,
    path: String,
}

impl Address {
    fn parse(raw: &str) -> Result<Self, Problem> {
        if raw.len() > 240 || !raw.is_ascii() {
            return Err(Problem::Source);
        }
        let after = raw.strip_prefix("https://").ok_or(Problem::Source)?;
        let (server, path) = after.split_at(after.find('/').unwrap_or(after.len()));
        let host = server.strip_suffix(":443").unwrap_or(server).to_ascii_lowercase();
        let path = if path.is_empty() { "/" } else { path };
        if !public_name(&host) || !public_path(path) {
            return Err(Problem::Source);
        }
        Ok(Self {
            host,
            path: path.to_owned(),
        })
    }
    fn text(&self) -> String {
        format!("https://{}{}", self.host, self.path)
    }
    fn form_action(&self, action: &str) -> Result<Self, Problem> {
        let direct = if action.starts_with("https://") {
            action.to_owned()
        } else if action.starts_with('/') {
            format!("https://{}{action}", self.host)
        } else {
            let base = self.path.rsplit_once('/').ok_or(Problem::Source)?.0;
            format!("https://{}{base}/{action}", self.host)
        };
        let target = Self::parse(&direct).map_err(|_| Problem::Unsafe)?;
        let leaf = target.path.trim_end_matches('/').rsplit('/').next().unwrap_or("");
        let stem = leaf.split('.').next().unwrap_or("").to_ascii_lowercase();
        if target.host != self.host
            || !matches!(
                stem.as_str(),
                "s" | "so"
                    | "search"
                    | "sitesearch"
                    | "site-search"
                    | "site_search"
                    | "websearch"
                    | "searchresults"
                    | "query"
                    | "sousuo"
                    | "find"
                    | "results"
                    | "search-result"
                    | "search-results"
                    | "search_result"
                    | "search_results"
            )
        {
            return Err(Problem::Unsafe);
        }
        Ok(target)
    }
}

/// Only a synthetic, public origin can be suggested from a selected
/// browser. Reject paths containing private state before discarding them.
pub fn public_origin(raw: &str) -> Result<String, Problem> {
    let a = Address::parse(raw)?;
    Ok(format!("https://{}/", a.host))
}

/// A passive citation may include a short numeric article ID. It cannot
/// become a search plan, HTTP destination, launch target or form action.
pub(crate) fn citation_page(raw: &str) -> Option<String> {
    let (host, path) = raw.strip_prefix("https://")?.split_once('/')?;
    let root = Address::parse(&format!("https://{host}/")).ok()?;
    if [
        "google.com",
        "google.cn",
        "bing.com",
        "baidu.com",
        "sogou.com",
        "so.com",
        "duckduckgo.com",
        "yahoo.com",
        "yandex.com",
    ]
    .iter()
    .any(|h| root.host == *h || root.host.ends_with(&format!(".{h}")))
        || raw.len() > 512
        || path.len() > 160
        || path.contains("//")
    {
        return None;
    }
    let path_test = path
        .split('/')
        .map(|part| {
            if (1..=6).contains(&part.len()) && part.bytes().all(|b| b.is_ascii_digit()) {
                "article"
            } else {
                part
            }
        })
        .collect::<Vec<_>>()
        .join("/");
    public_path(&format!("/{path_test}")).then(|| format!("{}{path}", root.text()))
}

fn public_name(host: &str) -> bool {
    let Some((prefix, tld)) = host.rsplit_once('.') else {
        return false;
    };
    if prefix.is_empty()
        || !tld.bytes().all(|c| c.is_ascii_lowercase())
        || !(tld.len() == 2
            || matches!(
                tld,
                "com"
                    | "net"
                    | "edu"
                    | "org"
                    | "gov"
                    | "info"
                    | "int"
                    | "museum"
                    | "name"
                    | "biz"
                    | "school"
                    | "college"
                    | "academy"
                    | "university"
                    | "education"
                    | "news"
                    | "tech"
                    | "app"
                    | "dev"
                    | "science"
                    | "cloud"
                    | "online"
                    | "site"
                    | "xyz"
            ))
    {
        return false;
    }
    if [
        "nip.io",
        "sslip.io",
        "xip.io",
        "lvh.me",
        "localtest.me",
        "localhost.direct",
        "vcap.me",
        "traefik.me",
        "example.org",
        "example.net",
        "example.com",
    ]
    .iter()
    .any(|suffix| host == *suffix || host.ends_with(&format!(".{suffix}")))
    {
        return false;
    }
    host.split('.').all(|label| {
        !label.is_empty()
            && label.len() <= 63
            && !label.starts_with('-')
            && !label.ends_with('-')
            && !label.starts_with("xn--")
            && !label.starts_with("0x")
            && label.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'-')
            && label.bytes().any(|c| c.is_ascii_alphabetic())
            && !matches!(
                label,
                "localhost"
                    | "local"
                    | "internal"
                    | "intranet"
                    | "corp"
                    | "lan"
                    | "home"
                    | "router"
                    | "metadata"
                    | "private"
                    | "login"
                    | "auth"
                    | "sso"
                    | "accounts"
                    | "admin"
                    | "autodiscover"
                    | "wpad"
            )
    })
}

fn public_path(path: &str) -> bool {
    if path == "/" {
        return true;
    }
    let Some(rest) = path.strip_prefix('/') else {
        return false;
    };
    let parts = rest.strip_suffix('/').unwrap_or(rest);
    if !path.starts_with('/') || path.contains("//") || parts.is_empty() || parts.split('/').count() > 6 {
        return false;
    }
    parts.split('/').all(|part| {
        let lower = part.to_ascii_lowercase();
        let (stem, extension) = lower.split_once('.').unwrap_or((&lower, ""));
        !stem.is_empty()
            && stem.len() <= 36
            && !part.ends_with('.')
            && stem
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
            && stem.bytes().any(|c| c.is_ascii_alphabetic())
            && (stem.len() < 16 || !stem.bytes().any(|c| c.is_ascii_digit()))
            && ![
                "token",
                "secret",
                "login",
                "signin",
                "logout",
                "account",
                "password",
                "profile",
                "dashboard",
                "admin",
                "auth",
                "callback",
                "private",
                "delete",
                "session",
                "download",
                "upload",
                "oauth",
                "redirect",
                "reset",
            ]
            .iter()
            .any(|k| stem.contains(k))
            && matches!(
                extension,
                "" | "htm" | "html" | "shtml" | "php" | "asp" | "aspx" | "jsp" | "do"
            )
    })
}

fn valid_query(s: &str) -> bool {
    let lower = s.to_ascii_lowercase();
    let compact: String = lower.chars().filter(|c| !c.is_whitespace()).collect();
    if [
        "密码",
        "密碼",
        "口令",
        "验证码",
        "驗證碼",
        "密钥",
        "密鑰",
        "password",
        "passcode",
        "otp",
        "api_key",
        "apikey",
        "access_token",
        "token",
        "secret",
        "pin",
    ]
    .iter()
    .any(|key| {
        compact
            .match_indices(key)
            .any(|(i, _)| compact[i + key.len()..].starts_with(['为', '是', '=', ':', '：']))
    }) {
        return false;
    }
    (1..=120).contains(&s.chars().count())
        && s == s.trim()
        && clean(s)
        && !s.contains(['@', '\\', '\u{fffe}', '\u{ffff}', '\u{fffd}'])
        && ![
            "://",
            "javascript:",
            "file:",
            "data:",
            "token=",
            "apikey=",
            "api_key=",
            "access_token",
            "password=",
            "bearer ",
            "-----begin",
            "sk-",
            "cookie:",
            "authorization:",
        ]
        .iter()
        .any(|m| lower.contains(m))
}

fn encode(s: &str) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Plan {
    source: Source,
    site: Address,
    queries: Vec<String>,
    output: Output,
}
impl Plan {
    pub fn new(source: Source, site: &str, queries: Vec<String>, output: Output) -> Result<Self, Problem> {
        if !(1..=MAX_TOPICS).contains(&queries.len()) {
            return Err(Problem::Limit);
        }
        for (i, q) in queries.iter().enumerate() {
            if !valid_query(q) || queries[..i].iter().any(|other| other.eq_ignore_ascii_case(q)) {
                return Err(Problem::Query);
            }
        }
        let site = Address::parse(source.fixed().unwrap_or(site))?;
        Ok(Self {
            source,
            site,
            queries,
            output,
        })
    }
    pub fn destination(&self) -> String {
        self.site.text()
    }
    pub fn queries(&self) -> &[String] {
        &self.queries
    }
    pub fn output(&self) -> Output {
        self.output
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Form {
    site: Address,
    key: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct Request {
    run: u64,
    number: usize,
    target: Address,
    keyword: Option<(String, String)>,
}
impl Request {
    fn path(&self) -> String {
        match &self.keyword {
            Some((key, q)) => format!("{}?{key}={}", self.target.path, encode(q)),
            None => self.target.path.clone(),
        }
    }
    fn url(&self) -> String {
        format!("https://{}{}", self.target.host, self.path())
    }
}

struct Page {
    request: Request,
    url: String,
    body: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Entry {
    title: String,
    snippet: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Section {
    query: String,
    url: String,
    results: Vec<Entry>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Report {
    plan: Plan,
    sections: Vec<Section>,
}
impl Report {
    pub fn belongs(&self, plan: &Plan) -> bool {
        self.plan == *plan
            && self.sections.len() == plan.queries.len()
            && self
                .sections
                .iter()
                .zip(&plan.queries)
                .all(|(s, q)| s.query == *q && !s.results.is_empty())
    }
    /// The UI may install only the unchanged preview of a complete
    /// report authorized for one draft. Preview-only never gains write access.
    pub fn reviewed_draft(&self, plan: &Plan, shown: &str, chinese: bool) -> Result<String, Problem> {
        if plan.output == Output::Preview || !self.belongs(plan) {
            return Err(Problem::Unbound);
        }
        let body = self.render(chinese)?;
        if body != shown {
            return Err(Problem::Unbound);
        }
        Ok(body)
    }
    pub fn render(&self, chinese: bool) -> Result<String, Problem> {
        if !self.belongs(&self.plan) {
            return Err(Problem::Unbound);
        }
        let mut parts = vec![
            if chinese {
                "公开检索摘录 · 请核对原始来源"
            } else {
                "Public search excerpts · Verify against the original sources"
            }
            .to_owned(),
        ];
        for (i, s) in self.sections.iter().enumerate() {
            parts.push(s.render(chinese, i + 1));
        }
        let text = parts.join("\r\n\r\n");
        if !document::valid_text(&text) {
            return Err(Problem::Limit);
        }
        Ok(text)
    }
}
impl Section {
    fn render(&self, chinese: bool, number: usize) -> String {
        let label = if chinese { "检索来源" } else { "Search source" };
        let mut out = format!("{number}. {}\r\n{label}  {}\r\n", self.query, self.url);
        for row in &self.results {
            out.push_str(&format!("\r\n• {}\r\n  {}", row.title, row.snippet));
        }
        out
    }
}

pub enum Progress {
    Opening(usize, String),
    Checked(String),
}

const STOP: u8 = 1;
const CLAIMED: u8 = 2;

/// Grant exactly one outgoing GET at a time. The same atomic state is
/// revoked by Stop. A sent request cannot be unsent or authorize another.
#[derive(Default, Clone)]
pub struct Stop(Arc<AtomicU8>);
impl Stop {
    pub fn cancel(&self) {
        self.0.fetch_or(STOP, SeqCst);
    }
    pub fn cancelled(&self) -> bool {
        self.0.load(SeqCst) & STOP != 0
    }
}

struct Step<'a> {
    stop: &'a Stop,
    until: Instant,
}
impl Step<'_> {
    fn check(&self) -> Result<(), Problem> {
        if self.stop.cancelled() {
            return Err(Problem::Cancelled);
        }
        if Instant::now() >= self.until {
            return Err(Problem::Timeout);
        }
        Ok(())
    }
    fn claim(&self) -> Result<(), Problem> {
        self.check()?;
        self.stop
            .0
            .compare_exchange(0, CLAIMED, SeqCst, SeqCst)
            .map_err(|_| Problem::Cancelled)?;
        self.check()
    }
}

impl Plan {
    #[cfg(windows)]
    pub fn search(&self, stop: &Stop, chinese: bool, progress: impl FnMut(Progress)) -> Result<Report, Problem> {
        self.run(stop, chinese, progress, transport::get)
    }

    #[cfg(any(windows, test))]
    fn run(
        &self,
        stop: &Stop,
        chinese: bool,
        mut progress: impl FnMut(Progress),
        mut get: impl FnMut(&Request, &Step<'_>) -> Result<Page, Problem>,
    ) -> Result<Report, Problem> {
        use std::sync::atomic::AtomicU64;
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let run = NEXT.fetch_add(1, SeqCst);
        let until = Instant::now() + BUDGET;
        let mut fetch = |request: Request, progress: &mut dyn FnMut(Progress)| -> Result<String, Problem> {
            let step = Step {
                stop,
                until: until.min(Instant::now() + MAX_REQUEST),
            };
            step.check()?;
            progress(Progress::Opening(request.number, request.url()));
            step.check()?;
            let page = get(&request, &step)?;
            step.check()?;
            if page.request != request || page.url != request.url() {
                return Err(Problem::Unbound);
            }
            if page.body.len() > MAX_HTML {
                return Err(Problem::Limit);
            }
            stop.0
                .compare_exchange(CLAIMED, 0, SeqCst, SeqCst)
                .map_err(|_| Problem::Cancelled)?;
            Ok(page.body)
        };
        let form = if self.source == Source::Site {
            let body = fetch(
                Request {
                    run,
                    number: 0,
                    target: self.site.clone(),
                    keyword: None,
                },
                &mut progress,
            )?;
            html::form(&body, &self.site)?
        } else {
            Form {
                site: self.site.clone(),
                key: if self.source == Source::Baidu { "wd" } else { "q" }.into(),
            }
        };
        let mut sections = Vec::new();
        for (i, q) in self.queries.iter().enumerate() {
            let request = Request {
                run,
                number: i + 1,
                target: form.site.clone(),
                keyword: Some((form.key.clone(), q.clone())),
            };
            let url = request.url();
            let html = fetch(request, &mut progress)?;
            let results = html::entries(&html, q, self.source)?;
            let section = Section {
                query: q.clone(),
                url,
                results,
            };
            Step { stop, until }.check()?;
            progress(Progress::Checked(section.render(chinese, i + 1)));
            sections.push(section);
        }
        Step { stop, until }.check()?;
        Ok(Report {
            plan: self.clone(),
            sections,
        })
    }
}

#[cfg(test)]
mod tests;
