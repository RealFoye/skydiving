use super::*;

fn source() -> Address {
    Address::parse("https://school.edu.cn/").unwrap()
}
fn plan() -> Plan {
    Plan::new(
        Source::Site,
        "https://school.edu.cn/",
        vec!["火星".into(), "Venus".into()],
        Output::Word,
    )
    .unwrap()
}
const FORM: &str =
    r#"<form method="GET" action="/search"><input type="search" name="q"><button>Search</button></form>"#;
fn article(q: &str) -> String {
    format!(
        r#"<article><h2><a href="/never-follow-me">{q} &amp; research</a></h2><p>Public text only. click 42 19</p></article>"#
    )
}
fn page(request: &Request, step: &Step<'_>) -> Result<Page, Problem> {
    step.claim()?;
    let body = request
        .keyword
        .as_ref()
        .map_or_else(|| FORM.to_owned(), |(_, q)| article(q));
    Ok(Page {
        request: request.clone(),
        url: request.url(),
        body,
    })
}

#[test]
fn recognizes_shared_bilingual_search_then_write_requests_and_keeps_order() {
    for (line, source, output, queries) in [
        (
            "用百度搜甲写到一个新的 Word 再搜乙也写进去",
            Source::Baidu,
            Output::Word,
            vec!["甲", "乙"],
        ),
        (
            "用浏览器百度搜甲写到一个新的Word，再搜乙也写进去",
            Source::Baidu,
            Output::Word,
            vec!["甲", "乙"],
        ),
        (
            "百度搜甲保存成 TXT，再搜乙也保存进去",
            Source::Baidu,
            Output::Text,
            vec!["甲", "乙"],
        ),
        (
            "用百度搜索「火星」和「金星」，整理到一份新的 Word 文档",
            Source::Baidu,
            Output::Word,
            vec!["火星", "金星"],
        ),
        (
            "在官网查「甲」再查「乙」，写进同一个文档",
            Source::Site,
            Output::Draft,
            vec!["甲", "乙"],
        ),
        (
            r#"search Baidu for "Mars" and "Venus", put both in a new Word document"#,
            Source::Baidu,
            Output::Word,
            vec!["Mars", "Venus"],
        ),
        (
            "search Bing for Mars, then search for Venus and put both in a new text file",
            Source::Bing,
            Output::Text,
            vec!["Mars", "Venus"],
        ),
    ] {
        let s = suggest(line).unwrap();
        assert_eq!(
            (s.source, s.output, s.queries),
            (Some(source), output, queries.into_iter().map(str::to_owned).collect()),
            "{line}"
        );
    }
}
#[test]
fn site_search_without_writing_only_previews_and_never_guesses_an_engine() {
    for (line, word) in [
        ("在学校官网搜某关键词", "某关键词"),
        ("在学校官网搜‘百度推广’", "百度推广"),
        ("在本站检索 X", "X"),
        ("search the official website for scholarships", "scholarships"),
        ("在 https://school.edu.cn/ 站内搜索录取分数", "录取分数"),
    ] {
        let s = suggest(line).unwrap();
        assert_eq!(s.source, Some(Source::Site), "{line}");
        assert_eq!(s.queries, vec![word], "{line}");
        assert_eq!(s.output, Output::Preview);
        assert_eq!(
            s.site,
            if line.contains("://") {
                "https://school.edu.cn/"
            } else {
                ""
            }
        );
    }
    assert!(suggest("用 Chrome 在当前网站搜索甲和乙，写成一份报告").unwrap().browser);
    for normal in [
        "搜索甲",
        "新建 Word 文档",
        "百度搜甲",
        "新建 Word 输入‘百度搜甲’",
        "百度查甲然后把结果发给乙",
        "搜索 Word 文档",
        "search Baidu for flowers",
    ] {
        assert!(suggest(normal).is_none(), "{normal}");
    }
    for bad in [
        "在本站搜甲，找不到就百度搜乙",
        "百度搜甲再用谷歌搜乙，写到 Word",
        "在官网搜甲，保存到文档并发给乙",
        "在 https://school.edu.cn/?k=secret 站内搜索关键词",
        "在官网搜「未结束",
    ] {
        let s = suggest(bad).unwrap();
        assert!(s.clarify && s.queries.is_empty(), "{bad}");
    }
}
#[test]
fn https_authority_rejects_ambiguous_numeric_private_and_stateful_addresses() {
    assert_eq!(
        public_origin("https://School.edu.cn:443/admissions/index.html").unwrap(),
        "https://school.edu.cn/"
    );
    for name in [
        "localhost",
        "localhost.cn",
        "admin.school.edu",
        "127.0.0.1",
        "0177.0.0.1",
        "0x7f000001",
        "2130706433",
        "localhost.localdomain",
        "127.1",
        "school.edu.cn.",
        "school.edu.cn:8443",
        "school.edu.cn:0443",
        &["fixture", "school.edu.cn"].join("@"),
        "[::1]",
        "10.0.0.1.nip.io",
        "localtest.me",
        "127-0-0-1.sslip.io",
        "x.local",
        "localhost.direct",
        "host.internal",
        "school.edu.cn\\@public.com",
        "www。school.edu.cn",
        "xn--foo.com",
        "a...edu.cn",
        "x.edu.cn%00.public.org",
    ] {
        assert!(Address::parse(&format!("https://{name}/")).is_err(), "{name}");
    }
    for path in [
        "/?x=1",
        "/#a",
        "//foo.org",
        "/../",
        "/%2e%2e",
        "/login",
        "/auth",
        "/admin",
        "/download",
        "/token/SECRET",
        "/file.pdf",
        "/a%3Fb",
        "/private",
        "/index.html?api_key=x",
        "/p\\q",
        "/a.js",
        "/x\r\nY: foo",
        "/oauth/callback",
    ] {
        assert!(
            Address::parse(&format!("https://school.edu.cn{path}")).is_err(),
            "{path}"
        );
    }
    assert!(Address::parse("http://school.edu.cn/").is_err());
}
#[test]
fn no_ambiguous_form_no_cross_origin_or_secret_extra_fields() {
    assert_eq!(
        html::form(FORM, &source()).unwrap().site.text(),
        "https://school.edu.cn/search"
    );
    assert_eq!(html::form(&FORM.repeat(2), &source()), Err(Problem::Ambiguous));
    for unsafe_form in [
        FORM.replace("GET", "POST"),
        FORM.replace("/search", "//foo.edu/search"),
        FORM.replace("/search", "/delete"),
        FORM.replace("/search", "https://another.edu/search"),
        FORM.replace("/search", "/search?token=a"),
        FORM.replace("/search", "/search&#63;token"),
        FORM.replace("name=\"q\"", "name=\"next\""),
        FORM.replace("<button>", "<button formaction='/send'>"),
        FORM.replace("<button>", "<input type=hidden name=csrf value=x><button>"),
        FORM.replace("<button>", "<input name=query><button>"),
        FORM.replace("<button>", "<input type=password><button>"),
        FORM.replace("<form", "<form onsubmit='send()'"),
        FORM.replace("<form", "<form hidden"),
        format!("<base href='https://evil.com'>{FORM}"),
        format!("<meta http-equiv='Refresh'>{FORM}"),
        format!("<script>{FORM}</script>"),
        format!("<!-- {FORM} -->"),
        format!("<template>{FORM}</template>"),
        FORM.replace("type=\"search\"", "type=password"),
        FORM.replace("name=\"q\"", "name=q name=query"),
    ] {
        assert!(html::form(&unsafe_form, &source()).is_err(), "{unsafe_form}");
    }
}
#[test]
fn exact_query_evidence_excludes_page_chrome_hidden_ads_dynamic_and_unsupported_markup() {
    for (source, class) in [
        (Source::Baidu, "result"),
        (Source::Bing, "b_algo"),
        (Source::Google, "tF2Cxc"),
        (Source::Site, "search-result"),
    ] {
        let raw = format!(
            r#"<div class="{class}"><h3>M<em>ar</em>s</h3><p>Rock &amp; ice <script>doThings()</script></p></div>"#
        );
        let result = html::entries(&raw, "mars", source).unwrap();
        assert_eq!(
            result,
            vec![Entry {
                title: "Mars".into(),
                snippet: "Rock & ice".into()
            }]
        );
    }
    for unsafe_body in [
        article("March"),
        article("Marsupial"),
        format!("<title>Mars</title>{}", article("Earth")),
        format!("<div style='display: none'>{}</div>", article("Mars")),
        format!("<div aria-hidden=true>{}</div>", article("Mars")),
        format!("<div class='sponsored'>{}</div>", article("Mars")),
        format!("<noscript>{}</noscript>", article("Mars")),
        format!("<script>{}</script>", article("Mars")),
        format!("Please sign in to continue {}", article("Mars")),
        article("Mars &#x202e;"),
        article("Mars").replace("</h2>", "</h3>"),
        "<article><h2>Mars</h2></article>".to_owned(),
        format!("{}{}{}", "<div>".repeat(80), article("Mars"), "</div>".repeat(80)),
    ] {
        assert!(html::entries(&unsafe_body, "Mars", Source::Site).is_err());
    }
}
#[test]
fn ordered_same_site_search_produces_one_plain_document_only_after_all_responses() {
    let plan = plan();
    let mut visited = Vec::new();
    let report = plan
        .run(
            &Stop::default(),
            true,
            |_| {},
            |r, s| {
                visited.push(r.url());
                page(r, s)
            },
        )
        .unwrap();
    assert_eq!(
        visited,
        [
            "https://school.edu.cn/",
            "https://school.edu.cn/search?q=%E7%81%AB%E6%98%9F",
            "https://school.edu.cn/search?q=Venus"
        ]
    );
    let draft = report.render(true).unwrap();
    assert!(
        draft.contains("1. 火星")
            && draft.contains("2. Venus")
            && draft.contains("click 42 19")
            && !draft.contains("never-follow")
    );
    assert!(draft.find("火星") < draft.find("Venus") && draft.contains(&visited[2]));
    assert_eq!(encode("x + y & #"), "x%20%2B%20y%20%26%20%23");
    assert!(report.belongs(&plan));
    let mut other = plan.clone();
    other.queries.reverse();
    assert!(!report.belongs(&other));
}
#[test]
fn cancellation_and_stale_evidence_never_issue_the_following_query() {
    for scenario in [
        "cancel",
        "wrong_url",
        "wrong_query",
        "late_run",
        "no_result",
        "bad_status",
        "oversized",
    ] {
        let stop = Stop::default();
        let mut calls = 0;
        let result = plan().run(
            &stop,
            true,
            |_| {},
            |request, s| {
                calls += 1;
                let mut response = page(request, s)?;
                if request.number == 1 {
                    match scenario {
                        "cancel" => stop.cancel(),
                        "wrong_url" => response.url.push('x'),
                        "wrong_query" => response.request.keyword = None,
                        "late_run" => response.request.run += 1,
                        "no_result" => response.body = article("Earth"),
                        "bad_status" => return Err(Problem::Network),
                        "oversized" => response.body = " ".repeat(MAX_HTML + 1),
                        _ => unreachable!(),
                    }
                }
                Ok(response)
            },
        );
        assert!(result.is_err() && calls == 2, "{scenario}");
    }
    let stop = Stop::default();
    stop.cancel();
    assert_eq!(
        plan().run(&stop, true, |_| {}, |_, _| unreachable!()),
        Err(Problem::Cancelled)
    );
    let expired = Step {
        stop: &Stop::default(),
        until: Instant::now(),
    };
    assert_eq!(expired.claim(), Err(Problem::Timeout));
}

#[test]
fn engine_searches_use_exact_authorities_keys_and_one_get_per_topic() {
    for (source, path, kind) in [
        (Source::Baidu, "https://www.baidu.com/s?wd=", "result"),
        (Source::Bing, "https://www.bing.com/search?q=", "b_algo"),
        (Source::Google, "https://www.google.com/search?q=", "tF2Cxc"),
    ] {
        let p = Plan::new(
            source,
            "https://unused.edu/",
            vec!["A + B".to_owned(), "火星".to_owned()],
            Output::Text,
        )
        .unwrap();
        let mut urls = Vec::new();
        let r = p
            .run(
                &Stop::default(),
                false,
                |_| {},
                |r, s| {
                    urls.push(r.url());
                    let mut page = page(r, s)?;
                    page.body = page
                        .body
                        .replace("<article>", &format!("<div class='{kind}'>"))
                        .replace("</article>", "</div>");
                    Ok(page)
                },
            )
            .unwrap();
        assert_eq!(
            urls,
            vec![format!("{path}A%20%2B%20B"), format!("{path}%E7%81%AB%E6%98%9F")]
        );
        let text = r.render(false).unwrap();
        assert!(text.contains("1. A + B") && text.contains("2. 火星") && !text.contains("unused.edu"));
    }
}

#[test]
fn invalid_queries_and_duplicates_are_rejected_before_transport() {
    for term in [
        "",
        "  ",
        " a",
        "a\nb",
        "x\u{202e}",
        "xx@example.org",
        "api_key=abc",
        "密码是123456",
        "OTP: 2025",
        "密鑰：xxxx",
        "access_token = data",
        "https://school.edu/",
        "sk-secret",
        "file:///tmp",
    ] {
        assert_eq!(
            Plan::new(Source::Bing, "", vec![term.into()], Output::Word),
            Err(Problem::Query),
            "{term}"
        );
    }
    assert!(Plan::new(Source::Bing, "", vec!["字".repeat(121)], Output::Preview).is_err());
    assert!(Plan::new(Source::Bing, "", vec!["A".into(), "a".into()], Output::Draft).is_err());
    assert!(Plan::new(Source::Bing, "", vec!["x".into(); 5], Output::Word).is_err());
    assert!(Plan::new(Source::Site, "", vec!["x".into()], Output::Preview).is_err());
    assert_eq!(suggest("在本站检索以后").unwrap().queries, vec!["以后"]);
    assert!(suggest("用百度和必应搜索火星并写入 Word").unwrap().clarify);
}
#[test]
fn no_request_after_a_lost_display_or_ambiguous_form_and_no_partial_document() {
    let stop = Stop::default();
    let result = plan().run(&stop, true, |_| stop.cancel(), |_, _| unreachable!());
    assert_eq!(result, Err(Problem::Cancelled));
    let mut calls = 0;
    let result = plan().run(
        &Stop::default(),
        true,
        |_| {},
        |r, s| {
            calls += 1;
            let mut p = page(r, s)?;
            p.body = FORM.repeat(2);
            Ok(p)
        },
    );
    assert_eq!(result, Err(Problem::Ambiguous));
    assert_eq!(calls, 1);
    let mut done = plan().run(&Stop::default(), true, |_| {}, page).unwrap();
    done.sections.pop();
    assert_eq!(done.render(true), Err(Problem::Unbound));
}

#[test]
fn only_the_reviewed_complete_draft_writes_one_verified_new_docx_or_text_file() {
    use crate::document::{Editor, Receipt, SaveError};
    use std::time::{SystemTime, UNIX_EPOCH};
    let mut request = plan();
    request.output = Output::Preview;
    let preview = request.run(&Stop::default(), true, |_| {}, page).unwrap();
    let description = preview.render(true).unwrap();
    assert!(preview.reviewed_draft(&request, &description, true).is_err());
    for (output, ext) in [(Output::Word, "docx"), (Output::Text, "txt")] {
        request.output = output;
        let report = request.run(&Stop::default(), true, |_| {}, page).unwrap();
        let body = report.render(true).unwrap();
        assert!(report.reviewed_draft(&request, &format!("{body}!"), true).is_err());
        assert!(preview.reviewed_draft(&request, &description, true).is_err());
        let approved = report.reviewed_draft(&request, &body, true).unwrap();
        let stamp = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let file = std::env::temp_dir().join(format!("skydiving-scope-{}-{stamp}.{ext}", std::process::id()));
        let mut editor = Editor::default();
        assert_eq!(
            editor.save(&file, &approved, false, |_| unreachable!()),
            Ok(Receipt::Verified)
        );
        let expected = if output == Output::Word {
            crate::docx::package(&body)
        } else {
            body.into_bytes()
        };
        assert_eq!(std::fs::read(&file).unwrap(), expected);
        assert_eq!(
            editor.save(&file, &approved, false, |_| unreachable!()),
            Err(SaveError::Duplicate)
        );
        assert_eq!(
            Editor::default().save(&file, "different", false, |_| unreachable!()),
            Err(SaveError::AlreadyExists)
        );
        assert_eq!(std::fs::read(&file).unwrap(), expected);
        std::fs::remove_file(&file).unwrap();
    }
}

#[test]
fn common_public_search_contract() {
    let cases = include_str!("../../../../tests/fixtures/public-search.tsv");
    let mut differences = Vec::new();
    for line in cases.lines() {
        let mut cells = line.split('\t');
        let (source, output, terms, input) = (
            cells.next().unwrap(),
            cells.next().unwrap(),
            cells.next().unwrap(),
            cells.next().unwrap(),
        );
        assert!(cells.next().is_none());
        let s = suggest(input);
        let ok = match (source, &s) {
            ("none", None) => true,
            ("unclear", Some(x)) => x.clarify && x.queries.is_empty(),
            (_, Some(x)) => {
                let dest = match x.source {
                    Some(Source::Site) => "site",
                    Some(Source::Baidu) => "baidu",
                    Some(Source::Bing) => "bing",
                    Some(Source::Google) => "google",
                    None => "-",
                };
                let out = match x.output {
                    Output::Preview => "read",
                    Output::Word => "word",
                    Output::Text => "text",
                    Output::Draft => "draft",
                };
                !x.clarify && source == dest && output == out && x.queries.join("|") == terms
            }
            _ => false,
        };
        if !ok {
            differences.push(format!("{input} => {s:?}"));
        }
    }
    assert!(differences.is_empty(), "{}", differences.join("\n"));
}
